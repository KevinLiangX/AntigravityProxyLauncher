package handler

import (
	"bytes"
	"context"
	"io"
	"log"
	"net/http"
	"strings"
	"sync/atomic"
	"time"

	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/config"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/provider"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/translator"
	"github.com/elazarl/goproxy"
)

// OpenAIHandler intercepts OpenAI-format API requests and routes them
// through configured providers.
type OpenAIHandler struct {
	providerRegistry   *provider.Registry
	translatorRegistry *translator.Registry
	routingConfig      *atomic.Pointer[config.RoutingConfig]
}

func NewOpenAIHandler(
	providerRegistry *provider.Registry,
	translatorRegistry *translator.Registry,
	routingConfig *atomic.Pointer[config.RoutingConfig],
) *OpenAIHandler {
	return &OpenAIHandler{
		providerRegistry:   providerRegistry,
		translatorRegistry: translatorRegistry,
		routingConfig:      routingConfig,
	}
}

func (h *OpenAIHandler) Name() string {
	return "OpenAI"
}

// Match checks if the request is an OpenAI-format chat completions request.
// Matches on: api.openai.com, any host with /chat/completions in path,
// or any known OpenAI-compatible endpoint patterns.
func (h *OpenAIHandler) Match(req *http.Request) bool {
	reqHost := req.URL.Host
	if reqHost == "" {
		reqHost = req.Host
	}
	if host, _, ok := strings.Cut(reqHost, ":"); ok {
		reqHost = host
	}

	// Match by host: openai.com or common OpenAI-compatible gateways
	openAIHosts := []string{"api.openai.com", "openai.com"}
	for _, h := range openAIHosts {
		if strings.Contains(reqHost, h) {
			return true
		}
	}

	// Match by path: any /chat/completions endpoint (generic OpenAI-compatible)
	if strings.Contains(req.URL.Path, "chat/completions") {
		return true
	}

	return false
}

func (h *OpenAIHandler) Handle(r *http.Request, ctx *goproxy.ProxyCtx) (*http.Request, *http.Response) {
	start := time.Now()
	log.Printf("[OpenAI] Intercepted: %s %s", r.URL.Host, r.URL.Path)

	bodyBytes, err := readRequestBodyCapped(r)
	if err != nil {
		log.Printf("[OpenAI] Rejecting request: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusRequestEntityTooLarge, "Request body too large")
	}

	if len(bodyBytes) > 256<<10 {
		log.Printf("[OpenAI] timing: body %d bytes read in %v", len(bodyBytes), time.Since(start))
	}
	// 解压 + 取模型名统一走一处：大请求可能带 Content-Encoding: gzip，
	// 不解开就认不出模型（静默绕过映射，上一次事故就是这么来的）。
	bodyBytes, modelName := decodeAndDetectFlatModel(r, bodyBytes, "OpenAI")
	if modelName == "" {
		logUnrecognizedBody("OpenAI", r, bodyBytes)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	log.Printf("[OpenAI] Detected model: %s", modelName)

	// Find matching routing rule
	// 请求内只取一次快照：若中途发生 SIGHUP，避免同一个请求混用新旧两份配置。
	rc := h.rc()

	rule := rc.FindMatchingRule(modelName, "openai")
	if rule == nil {
		// Fallback: match rules without source_type restriction (wildcard)
		rule = rc.FindMatchingRule(modelName, "")
	}

	var targetProviderID, targetModel string
	if rule != nil {
		targetProviderID, targetModel = rc.ResolveLLMRouterTarget(rule, bodyBytes, "openai")
	} else {
		// Direct model match: check if requested model matches any enabled provider's model (e.g. CodeBuddy's glm-5.2)
		for _, p := range rc.Providers {
			if !p.Enabled {
				continue
			}
			for _, m := range p.Models {
				if strings.EqualFold(m, modelName) {
					targetProviderID = p.ID
					targetModel = m
					break
				}
			}
			if targetProviderID != "" {
				break
			}
		}
	}

	if targetProviderID == "" || targetModel == "" {
		log.Printf("[OpenAI] No route or enabled provider found for model: %s", modelName)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	log.Printf("[OpenAI] Route matched: %s -> %s @ %s", modelName, targetModel, targetProviderID)

	// Look up provider. Local model servers (ollama / vllm / llama.cpp) often
	// need no API key, so only a missing provider entry blocks routing here.
	providerConfig := rc.GetProvider(targetProviderID)
	if providerConfig == nil {
		log.Printf("[OpenAI] Provider not configured: %s", targetProviderID)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	// Find translator (openai → provider type)
	trans := h.translatorRegistry.FindTranslator("openai", providerConfig.Type)
	if trans == nil {
		log.Printf("[OpenAI] No translator for openai->%s", providerConfig.Type)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	p, err := h.providerRegistry.GetProvider(targetProviderID)
	if err != nil {
		log.Printf("[OpenAI] Provider not found: %s", targetProviderID)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	// Translate request
	providerReq, err := trans.TranslateRequest(bodyBytes, targetModel)
	if err != nil {
		log.Printf("[OpenAI] Translation failed: %v", err)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}
	MarkExternalAPI(providerReq, r)

	log.Printf("[OpenAI] Translating %s -> %s (provider: %s)", modelName, targetModel, targetProviderID)

	if providerReq.Stream {
		streamCtx, streamCancel := context.WithTimeout(context.Background(), 30*time.Minute)
		return h.handleStreamRequest(r, streamCtx, streamCancel, p, providerReq, trans, modelName)
	}
	reqCtx, reqCancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer reqCancel()
	return h.handleNonStreamRequest(r, reqCtx, p, providerReq, trans, modelName)
}

func (h *OpenAIHandler) handleNonStreamRequest(
	r *http.Request,
	ctx context.Context,
	p provider.Provider,
	req *provider.ProviderRequest,
	t translator.Translator,
	sourceModel string,
) (*http.Request, *http.Response) {
	resp, err := p.SendRequest(ctx, req)
	if err != nil {
		log.Printf("[OpenAI] Provider error: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream provider error")
	}

	// For OpenAI→OpenAI translation with streaming-only providers (e.g. CodeBuddy),
	// SendRequest may fail. We let it bubble up as an error.
	oaiRespBytes, err := t.TranslateResponse(resp, sourceModel)
	if err != nil {
		log.Printf("[OpenAI] Response translation failed: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusInternalServerError, "Translation error")
	}

	return r, &http.Response{
		StatusCode: http.StatusOK,
		ProtoMajor: 1,
		ProtoMinor: 1,
		Header:     make(http.Header),
		Body:       io.NopCloser(bytes.NewBuffer(oaiRespBytes)),
		Request:    r,
	}
}

func (h *OpenAIHandler) handleStreamRequest(
	r *http.Request,
	ctx context.Context,
	cancel context.CancelFunc,
	p provider.Provider,
	req *provider.ProviderRequest,
	t translator.Translator,
	sourceModel string,
) (*http.Request, *http.Response) {
	streamStart := time.Now()
	chunks, err := p.SendStreamRequest(ctx, req)
	if err != nil {
		cancel()
		log.Printf("[OpenAI] Provider stream error: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream provider error")
	}

	upstreamDur := time.Since(streamStart)
	pr, pw := io.Pipe()
	state := translator.NewStreamState()

	go func() {
		defer pw.Close()
		defer cancel()
		var firstDur time.Duration
		defer func() {
			total := time.Since(streamStart)
			if total > 2*time.Second {
				log.Printf("[OpenAI] timing: upstream=%v first=%v total=%v", upstreamDur, firstDur, total)
			}
		}()

		writePipe := func(data []byte) bool {
			_, err := pw.Write(data)
			return err == nil
		}

		for {
			select {
			case <-r.Context().Done():
				return
			case chunk, ok := <-chunks:
				if !ok {
					return
				}
				if chunk.Error != nil {
					log.Printf("[OpenAI] Stream error: %v", chunk.Error)
					return
				}

				if chunk.Usage != nil {
					state.PromptTokens = chunk.Usage.PromptTokens
					state.CompletionTokens = chunk.Usage.CompletionTokens
				}

				events, err := t.TranslateStreamChunk(&chunk, sourceModel, state)
				if err != nil {
					log.Printf("[OpenAI] Chunk translation failed: %v", err)
					continue
				}
				if firstDur == 0 && (chunk.Delta != "" || len(chunk.ToolCalls) > 0) {
					firstDur = time.Since(streamStart)
				}
				if events != nil && !writePipe(events) {
					return // client disconnected
				}
			}
		}
	}()

	return r, &http.Response{
		StatusCode: http.StatusOK,
		ProtoMajor: 1,
		ProtoMinor: 1,
		Header: http.Header{
			"Content-Type":  {"text/event-stream"},
			"Cache-Control": {"no-cache"},
			"Connection":    {"keep-alive"},
		},
		Body:          pr,
		Request:       r,
		ContentLength: -1,
	}
}

// rc 返回当前路由配置快照。SIGHUP 热重载会原子替换指针，
// 因此每次请求都重新 Load，避免一直持着旧配置。
func (h *OpenAIHandler) rc() *config.RoutingConfig {
	return h.routingConfig.Load()
}
