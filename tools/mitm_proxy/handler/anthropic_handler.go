package handler

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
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

type AnthropicHandler struct {
	providerRegistry   *provider.Registry
	translatorRegistry *translator.Registry
	routingConfig      *atomic.Pointer[config.RoutingConfig]
}

func NewAnthropicHandler(
	providerRegistry *provider.Registry,
	translatorRegistry *translator.Registry,
	routingConfig *atomic.Pointer[config.RoutingConfig],
) *AnthropicHandler {
	return &AnthropicHandler{
		providerRegistry:   providerRegistry,
		translatorRegistry: translatorRegistry,
		routingConfig:      routingConfig,
	}
}

func (h *AnthropicHandler) Name() string {
	return "Anthropic"
}

func (h *AnthropicHandler) Match(req *http.Request) bool {
	reqHost := req.URL.Host
	if reqHost == "" {
		reqHost = req.Host
	}
	if host, _, ok := strings.Cut(reqHost, ":"); ok {
		reqHost = host
	}
	return strings.Contains(reqHost, "anthropic.com") && strings.Contains(req.URL.Path, "messages")
}

func (h *AnthropicHandler) Handle(r *http.Request, ctx *goproxy.ProxyCtx) (*http.Request, *http.Response) {
	log.Printf("[Anthropic] Intercepted API Call: %s", r.URL.Path)

	bodyBytes, err := readRequestBodyCapped(r)
	if err != nil {
		log.Printf("[Anthropic] Rejecting request: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusRequestEntityTooLarge, "Request body too large")
	}

	// 同一处缺口：压缩体的 json.Unmarshal 必然失败，会静默透传。
	bodyBytes = decodeRequestBody(r, bodyBytes, "Anthropic")

	var modelDetect struct {
		Model string `json:"model"`
	}
	if err := json.Unmarshal(bodyBytes, &modelDetect); err != nil || modelDetect.Model == "" {
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	log.Printf("[Anthropic] Detected model: %s", modelDetect.Model)

	// 请求内只取一次快照：若中途发生 SIGHUP，避免同一个请求混用新旧两份配置。
	rc := h.rc()

	rule := rc.FindMatchingRule(modelDetect.Model, "anthropic")
	if rule == nil {
		// Fallback: match rules without source_type restriction (wildcard)
		rule = rc.FindMatchingRule(modelDetect.Model, "")
	}

	var targetProviderID, targetModel string
	if rule != nil {
		targetProviderID, targetModel = rc.ResolveLLMRouterTarget(rule, bodyBytes, "anthropic")
	} else {
		// Direct model match: check if requested model matches any enabled provider's model
		for _, p := range rc.Providers {
			if !p.Enabled {
				continue
			}
			for _, m := range p.Models {
				if strings.EqualFold(m, modelDetect.Model) {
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
		log.Printf("[Anthropic] No route or enabled provider found for model: %s", modelDetect.Model)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	// Local model servers (ollama / vllm / llama.cpp) often need no API key,
	// so only a missing provider entry blocks routing here.
	providerConfig := rc.GetProvider(targetProviderID)
	if providerConfig == nil {
		log.Printf("[Anthropic] Provider not configured: %s", targetProviderID)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	trans := h.translatorRegistry.FindTranslator("anthropic", providerConfig.Type)
	if trans == nil {
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	p, err := h.providerRegistry.GetProvider(targetProviderID)
	if err != nil {
		log.Printf("[Anthropic] Provider not found: %s", targetProviderID)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}

	providerReq, err := trans.TranslateRequest(bodyBytes, targetModel)
	if err != nil {
		log.Printf("[Anthropic] Translation failed: %v", err)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return r, nil
	}
	MarkExternalAPI(providerReq, r)

	log.Printf("[Anthropic] Translating %s -> %s (provider: %s)", modelDetect.Model, targetModel, targetProviderID)

	if providerReq.Stream {
		streamCtx, streamCancel := context.WithTimeout(context.Background(), 30*time.Minute)
		return h.handleStreamRequest(r, streamCtx, streamCancel, p, providerReq, trans, modelDetect.Model)
	}
	reqCtx, reqCancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer reqCancel()
	return h.handleNonStreamRequest(r, reqCtx, p, providerReq, trans, modelDetect.Model)
}

func (h *AnthropicHandler) handleNonStreamRequest(
	r *http.Request,
	ctx context.Context,
	p provider.Provider,
	req *provider.ProviderRequest,
	t translator.Translator,
	sourceModel string,
) (*http.Request, *http.Response) {
	resp, err := p.SendRequest(ctx, req)
	if err != nil {
		log.Printf("[Anthropic] Provider error: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream provider error")
	}

	anthRespBytes, err := t.TranslateResponse(resp, sourceModel)
	if err != nil {
		log.Printf("[Anthropic] Response translation failed: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusInternalServerError, "Translation error")
	}

	return r, &http.Response{
		StatusCode: http.StatusOK,
		ProtoMajor: 1,
		ProtoMinor: 1,
		Header:     make(http.Header),
		Body:       io.NopCloser(bytes.NewBuffer(anthRespBytes)),
		Request:    r,
	}
}

func (h *AnthropicHandler) handleStreamRequest(
	r *http.Request,
	ctx context.Context,
	cancel context.CancelFunc,
	p provider.Provider,
	req *provider.ProviderRequest,
	t translator.Translator,
	sourceModel string,
) (*http.Request, *http.Response) {
	chunks, err := p.SendStreamRequest(ctx, req)
	if err != nil {
		cancel()
		log.Printf("[Anthropic] Provider stream error: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream provider error")
	}

	pr, pw := io.Pipe()
	state := translator.NewStreamState()
	msgID := newMsgID()

	go func() {
		defer pw.Close()
		defer cancel()

		writePipe := func(data []byte) bool {
			_, err := pw.Write(data)
			return err == nil
		}

		startMsg := map[string]interface{}{
			"type": "message_start",
			"message": map[string]interface{}{
				"id":      msgID,
				"type":    "message",
				"role":    "assistant",
				"content": []interface{}{},
				"model":   sourceModel,
			},
		}
		smBytes, _ := json.Marshal(startMsg)
		if !writePipe([]byte("event: message_start\ndata: ")) ||
			!writePipe(smBytes) ||
			!writePipe([]byte("\n\n")) {
			return
		}

		for {
			select {
			case <-r.Context().Done():
				return // client disconnected
			case chunk, ok := <-chunks:
				if !ok {
					return
				}
				if chunk.Error != nil {
					log.Printf("[Anthropic] Stream error: %v", chunk.Error)
					return
				}

				if chunk.Usage != nil {
					state.PromptTokens = chunk.Usage.PromptTokens
					state.CompletionTokens = chunk.Usage.CompletionTokens
				}

				events, err := t.TranslateStreamChunk(&chunk, sourceModel, state)
				if err != nil {
					log.Printf("[Anthropic] Chunk translation failed: %v", err)
					continue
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

func newMsgID() string {
	b := make([]byte, 12)
	rand.Read(b)
	return "msg_" + hex.EncodeToString(b)
}


// rc 返回当前路由配置快照。SIGHUP 热重载会原子替换指针，
// 因此每次请求都重新 Load，避免一直持着旧配置。
func (h *AnthropicHandler) rc() *config.RoutingConfig {
	return h.routingConfig.Load()
}
