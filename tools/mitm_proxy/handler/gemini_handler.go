package handler

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/config"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/provider"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/translator"
	"github.com/elazarl/goproxy"
)

type GeminiHandler struct {
	providerRegistry   *provider.Registry
	translatorRegistry *translator.Registry
	routingConfig      *atomic.Pointer[config.RoutingConfig]
	// catalog holds the per-account model catalog snapshots (see catalog_cache.go).
	catalog *catalogStore
}

func NewGeminiHandler(
	providerRegistry *provider.Registry,
	translatorRegistry *translator.Registry,
	routingConfig *atomic.Pointer[config.RoutingConfig],
) *GeminiHandler {
	return &GeminiHandler{
		providerRegistry:   providerRegistry,
		translatorRegistry: translatorRegistry,
		routingConfig:      routingConfig,
		catalog:            newCatalogStore(),
	}
}

func (h *GeminiHandler) Name() string {
	return "Gemini"
}

func (h *GeminiHandler) Match(req *http.Request) bool {
	reqHost := req.URL.Host
	if reqHost == "" {
		reqHost = req.Host
	}
	if host, _, ok := strings.Cut(reqHost, ":"); ok {
		reqHost = host
	}
	return strings.Contains(reqHost, "generativelanguage.googleapis.com") ||
		strings.Contains(reqHost, "cloudcode-pa.googleapis.com")
}

func (h *GeminiHandler) Handle(r *http.Request, ctx *goproxy.ProxyCtx) (*http.Request, *http.Response) {
	// Fast bypass for non-POST requests (GET / HEAD / OPTIONS) — AI generation is
	// always POST. fetchAvailableModels is exempt: it is cached and served here
	// with the model windows rewritten for routed models.
	if r.Method != http.MethodPost && !strings.Contains(r.URL.Path, "fetchAvailableModels") {
		return r, nil
	}

	// Fast bypass for known internal auxiliary/telemetry RPCs that never carry model payloads.
	// These are the auth/session calls (loadCodeAssist, listExperiments, fetchUserInfo, ...)
	// that keep the IDE/CLI login alive — route them through the retry-hardened
	// passthrough so a transient upstream disconnect (EOF) does not surface as a
	// dead login page with no feedback.
	if isNonModelRpc(r.URL.Path) {
		return h.geminiPassthrough(r, ctx, "")
	}

	// fetchAvailableModels: query models from local cache to avoid querying Google on every check
	if strings.Contains(r.URL.Path, "fetchAvailableModels") {
		return h.handleFetchAvailableModels(r, ctx)
	}

	log.Printf("[Gemini] Intercepted: %s %s", r.URL.Host, r.URL.Path)

	// Always attempt to read body and extract model — don't restrict by path.
	// Cloud Code may use non-standard paths for content generation.
	handleStart := time.Now()
	bodyBytes, err := readRequestBodyCapped(r)
	if err != nil {
		log.Printf("[Gemini] Rejecting request: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusRequestEntityTooLarge, "Request body too large")
	}
	if len(bodyBytes) > 256<<10 {
		log.Printf("[Gemini] timing: body %d bytes read in %v", len(bodyBytes), time.Since(handleStart))
	}
	// 大请求会被客户端 gzip 压缩，不先解开就认不出模型 → 整条映射链静默失效。
	bodyBytes = decodeRequestBody(r, bodyBytes, "Gemini")

	modelName := h.extractModelFromBody(bodyBytes)
	if modelName == "" {
		// 这条分支以前是静默透传：请求照旧发往 Google，模型映射完全没参与，
		// 而日志里除了 Intercepted 什么都看不到——用户只会觉得"映射没生效"。
		// 打一份指纹，让"认不出模型"这件事在日志里显形。
		log.Printf("[Gemini] No model field in body — passthrough without routing (size=%d, path=%s, content-type=%q, encoding=%q, top-keys=%v)",
			len(bodyBytes), r.URL.Path, r.Header.Get("Content-Type"), r.Header.Get("Content-Encoding"), jsonTopKeys(bodyBytes, 10))
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return h.geminiPassthrough(r, ctx, "")
	}

	log.Printf("[Gemini] Detected model: %s, searching routing rules...", modelName)

	// 请求内只取一次快照：若中途发生 SIGHUP，避免同一个请求混用新旧两份配置。
	rc := h.rc()

	rule := rc.FindMatchingRule(modelName, "google")
	if rule == nil {
		// Fallback: match rules without source_type restriction (wildcard)
		rule = rc.FindMatchingRule(modelName, "")
	}

	var targetProviderID, targetModel string
	if rule != nil {
		targetProviderID, targetModel = rc.ResolveLLMRouterTarget(rule, bodyBytes, "gemini")
	} else {
		// Direct model match: check if requested model matches any enabled provider's model (e.g. CodeBuddy)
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
		log.Printf("[Gemini] No routing rule or enabled provider matched for model=%s, passing through", modelName)
		bodyBytes = ensureThoughtSignatures(bodyBytes)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		r.ContentLength = int64(len(bodyBytes))
		r.Header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
		return h.geminiPassthrough(r, ctx, modelName)
	}

	log.Printf("[Gemini] Rule matched: %s -> %s @ %s", modelName, targetModel, targetProviderID)

	// Built-in Gemini routing: keep the original Google authentication and Gemini
	// wrapped request format, only substitute the model name, then passthrough.
	// No third-party provider config or API key is required.
	if targetProviderID == config.GeminiBuiltinProviderID {
		if targetModel != "" {
			patched := substituteGeminiModel(bodyBytes, targetModel)
			if patched == nil {
				log.Printf("[Gemini] Failed to substitute model for gemini_builtin, passing through")
				r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
				return h.geminiPassthrough(r, ctx, modelName)
			}
			log.Printf("[Gemini] gemini_builtin: substituting model %s -> %s", modelName, targetModel)
			bodyBytes = patched
		} else {
			log.Printf("[Gemini] gemini_builtin: no target model, passing through unchanged")
		}
		bodyBytes = ensureThoughtSignatures(bodyBytes)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		r.ContentLength = int64(len(bodyBytes))
		r.Header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
		// gemini_builtin keeps the live Google stream: the retry helper forwards
		// it unbuffered as soon as the headers arrive.
		return h.geminiPassthrough(r, ctx, modelName)
	}

	// Local model servers (ollama / vllm / llama.cpp) often need no API key,
	// so only a missing provider entry blocks routing here.
	providerConfig := rc.GetProvider(targetProviderID)
	if providerConfig == nil {
		log.Printf("[Gemini] Provider not configured: %s", targetProviderID)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return h.geminiPassthrough(r, ctx, modelName)
	}

	trans := h.translatorRegistry.FindTranslator("gemini", providerConfig.Type)
	if trans == nil {
		log.Printf("[Gemini] No translator for gemini->%s", providerConfig.Type)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return h.geminiPassthrough(r, ctx, modelName)
	}

	p, err := h.providerRegistry.GetProvider(targetProviderID)
	if err != nil {
		log.Printf("[Gemini] Provider not found: %s", targetProviderID)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return h.geminiPassthrough(r, ctx, modelName)
	}

	providerReq, err := trans.TranslateRequest(bodyBytes, targetModel)
	if err != nil {
		log.Printf("[Gemini] Translation failed: %v", err)
		r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
		return h.geminiPassthrough(r, ctx, modelName)
	}
	MarkExternalAPI(providerReq, r)

	log.Printf("[Gemini] Translating %s -> %s (provider: %s)", modelName, targetModel, targetProviderID)

	if providerReq.Stream {
		streamCtx, streamCancel := context.WithTimeout(context.Background(), 30*time.Minute)
		return h.handleStreamRequest(r, streamCtx, streamCancel, p, providerReq, trans, modelName)
	}
	reqCtx, reqCancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer reqCancel()
	return h.handleNonStreamRequest(r, reqCtx, p, providerReq, trans, modelName)
}

// geminiPassthrough forwards r upstream unchanged through the retry-hardened
// passthrough helper: transient upstream failures (EOF, 5xx, truncated body)
// are retried, and exhausted attempts surface a 502 instead of a silent nil.
// modelName is the model the client asked for, or "" for auxiliary RPCs; it is
// only used by the read-only rejection observer below.
func (h *GeminiHandler) geminiPassthrough(r *http.Request, ctx *goproxy.ProxyCtx, modelName string) (*http.Request, *http.Response) {
	bodyBytes, err := readRequestBody(r)
	if err != nil {
		log.Printf("[Gemini] Failed to read passthrough body: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Failed to read request body")
	}
	_, resp := passthroughWithRetry("Gemini", r, bodyBytes, ctx, passthroughMaxRetries)
	// Diagnostic only; inert unless ~/.config/antigravity/dump_rpc exists.
	dumpAuxRpcIfRequested(r.URL.Path, resp)
	// Read-only: records upstream 404s per model so future decisions can be made on
	// data. It never changes the response or the catalog.
	observeModelRejection(modelName, r, resp)
	return r, resp
}

func isNonModelRpc(path string) bool {
	// 只收"确定不携带模型载荷"的辅助 RPC。名单来自线上日志里实际出现过的路径
	// （见 PR 说明的统计），每一条都验证过请求体没有 model 字段：
	// writeTrajectoryAcls 只有 trajectoryId，retrieveUserQuotaSummary 只有配额查询参数。
	// streamGenerateContent / generateContent 是真正的模型调用，绝不能进这份名单。
	nonModelPaths := []string{
		"listExperiments",
		"fetchUserInfo",
		"loadCodeAssist",
		"recordTelemetry",
		"recordEvent",
		"checkEligibility",
		"heartbeat",
		"notifications",
		"writeTrajectoryAcls",
		"retrieveUserQuotaSummary",
		"fetchAdminControls",
	}
	for _, p := range nonModelPaths {
		if strings.Contains(path, p) {
			return true
		}
	}
	return false
}

func cloneHeader(src http.Header) http.Header {
	if src == nil {
		return make(http.Header)
	}
	dst := make(http.Header, len(src))
	for k, vv := range src {
		dst[k] = append([]string(nil), vv...)
	}
	return dst
}

func (h *GeminiHandler) handleFetchAvailableModels(r *http.Request, ctx *goproxy.ProxyCtx) (*http.Request, *http.Response) {
	bodyBytes, err := readRequestBodyCapped(r)
	if err != nil {
		log.Printf("[Gemini] fetchAvailableModels: cannot buffer request body: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusRequestEntityTooLarge, "Request body too large")
	}

	key := catalogAccountKey(r, bodyBytes)
	unlock := h.catalog.lockAccount(key)
	defer unlock()

	// 1. Fresh snapshot: serve it, and log the hit so the client's real refresh
	// cadence is measurable without MITM_DEBUG (it polls every 5 minutes).
	if entry, age, ok := h.catalog.lookup(key, catalogCacheTTL); ok {
		log.Printf("[Gemini] fetchAvailableModels: cache hit key=%s age=%v models=%d",
			key, age.Round(time.Second), entry.snapshot.modelCount())
		return r, catalogResponse(r, entry.snapshot, entry.header, h)
	}

	// 2. Refresh from upstream through the retry-hardened path (transport EOF and
	// 5xx are retried; this RPC used to be the only one without that safety net).
	log.Printf("[Gemini] fetchAvailableModels: refreshing from upstream (%s %s, key=%s)",
		r.URL.Host, r.URL.Path, key)
	started := time.Now()
	resp, rerr := roundTripWithRetry("Gemini", r, bodyBytes, ctx, passthroughMaxRetries)
	if rerr != nil || resp == nil || resp.Body == nil {
		log.Printf("[Gemini] fetchAvailableModels upstream error: %v", rerr)
		if stale := h.catalog.peek(key); stale != nil {
			log.Printf("[Gemini] fetchAvailableModels: serving stale snapshot age=%v models=%d",
				time.Since(stale.updatedAt).Round(time.Minute), stale.snapshot.modelCount())
			return r, catalogResponse(r, stale.snapshot, stale.header, h)
		}
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream error")
	}

	body, readErr := io.ReadAll(resp.Body)
	resp.Body.Close()
	if readErr != nil {
		log.Printf("[Gemini] fetchAvailableModels: truncated upstream body: %v", readErr)
		if stale := h.catalog.peek(key); stale != nil {
			return r, catalogResponse(r, stale.snapshot, stale.header, h)
		}
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream error")
	}

	next, perr := parseCatalog(body)
	if resp.StatusCode != http.StatusOK || perr != nil || next.modelCount() < minCatalogModels {
		// Error bodies and placeholders must never enter the cache: a cached 401
		// used to be replayed as a 200 with zero models for the whole TTL.
		log.Printf("[Gemini] fetchAvailableModels: not caching upstream status=%d models=%d err=%v",
			resp.StatusCode, next.modelCount(), perr)
		resp.Body = io.NopCloser(bytes.NewReader(body))
		resp.ContentLength = int64(len(body))
		return r, resp
	}

	// 3. Reconcile with the previous snapshot.
	//
	// A shrunken answer is usually a rollout bucket, not an entitlement change: the
	// same host answered 41 and 21 models one second apart (11/27 12:53), so sample
	// a few more times and take the fullest catalog any endpoint serves.
	//
	// Whatever no endpoint serves is genuinely gone for this account — it is dropped
	// rather than kept as `disabled: true`. A greyed row is unusable anyway, and
	// synthesising `disabled` turned an upstream entitlement loss into a picker full
	// of dead entries. Google's own `disabled` flag is passed through untouched.
	var prev *catalogEntry
	if entry := h.catalog.peek(key); entry != nil {
		prev = entry
	}
	var alt *catalogSnapshot
	didProbe := false
	enrich := prev == nil || missingRatio(prev.snapshot, next) > catalogShrinkGuard ||
		time.Since(prev.lastProbe) > catalogProbeInterval
	if enrich {
		didProbe = true
		switch {
		case prev == nil:
			log.Printf("[Gemini] fetchAvailableModels: cold start, sampling %d models from %s",
				next.modelCount(), r.URL.Host)
		case missingRatio(prev.snapshot, next) > catalogShrinkGuard:
			log.Printf("[Gemini] fetchAvailableModels: suspicious shrink %.0f%% (%d -> %d models), re-sampling",
				missingRatio(prev.snapshot, next)*100, prev.snapshot.modelCount(), next.modelCount())
		default:
			log.Printf("[Gemini] fetchAvailableModels: periodic widen, re-sampling")
		}
		next, alt = h.richestCatalog(ctx, r, bodyBytes, next)
	}

	lastProbe := time.Time{}
	if prev != nil {
		lastProbe = prev.lastProbe
	}
	if didProbe {
		lastProbe = time.Now()
	}
	now := time.Now()
	prevSnapshot := (*catalogSnapshot)(nil)
	var prevGrace map[string]time.Time
	if prev != nil {
		prevSnapshot, prevGrace = prev.snapshot, prev.grace
	}
	result := reconcileCatalog(prevSnapshot, next, alt, prevGrace, now)

	entry := &catalogEntry{
		snapshot:  result.Snapshot,
		header:    cloneHeader(resp.Header),
		updatedAt: now,
		summary:   summarizeAvailableModels(result.Snapshot.encode()),
		lastProbe: lastProbe,
		grace:     result.Grace,
	}

	changed := prev == nil || prev.summary != entry.summary
	h.catalog.store(key, entry)

	switch {
	case len(result.Held) > 0:
		log.Printf("[Gemini] fetchAvailableModels: holding %d model(s) no endpoint serves yet (grace %v): %v",
			len(result.Held), catalogModelGrace, result.Held)
	}
	switch {
	case len(result.Dropped) > 0:
		log.Printf("[Gemini] fetchAvailableModels: dropped %d model(s) no endpoint serves: %v",
			len(result.Dropped), result.Dropped)
	case len(result.Restored) > 0:
		log.Printf("[Gemini] fetchAvailableModels: restored %d model(s) still served by another endpoint: %v",
			len(result.Restored), result.Restored)
	}
	if changed {
		log.Printf("[Gemini] fetchAvailableModels models updated: [%d, upstream disabled=%d] %s",
			entry.snapshot.modelCount(), entry.snapshot.disabledCount(), entry.summary)
	} else {
		log.Printf("[Gemini] fetchAvailableModels: refreshed in %v, %d models (upstream disabled=%d, no change)",
			time.Since(started).Round(time.Millisecond), entry.snapshot.modelCount(),
			entry.snapshot.disabledCount())
	}

	return r, catalogResponse(r, entry.snapshot, entry.header, h)
}

// catalogResponse renders a snapshot as the client-visible response: window
// overrides are applied per response so a routing-config change takes effect
// without waiting for the snapshot to expire.
func catalogResponse(r *http.Request, snap *catalogSnapshot, hdr http.Header, h *GeminiHandler) *http.Response {
	body := h.applyModelWindowOverrides(snap.encode())
	header := cloneHeader(hdr)
	header.Del("Content-Encoding")
	header.Set("Content-Length", strconv.Itoa(len(body)))
	return &http.Response{
		StatusCode:    http.StatusOK,
		ProtoMajor:    1,
		ProtoMinor:    1,
		Header:        header,
		Body:          io.NopCloser(bytes.NewReader(body)),
		ContentLength: int64(len(body)),
		Request:       r,
	}
}

// probeCatalog asks one Cloud Code endpoint for the same catalog. It is used to
// arbitrate a suspicious shrink and to widen a cold-start sample, and returns nil
// whenever the probe cannot produce a usable answer.
func (h *GeminiHandler) probeCatalog(ctx *goproxy.ProxyCtx, r *http.Request, body []byte, host string) *catalogSnapshot {
	if ctx == nil || (ctx.Proxy == nil && ctx.RoundTripper == nil) || host == "" {
		return nil
	}
	altHost := host
	altReq := r.Clone(context.Background())
	urlCopy := *r.URL
	urlCopy.Host = altHost
	altReq.URL = &urlCopy
	altReq.Host = altHost
	altReq.Body = io.NopCloser(bytes.NewBuffer(body))
	altReq.ContentLength = int64(len(body))
	altReq.Header = cloneHeader(r.Header)
	altReq.Header.Set("Content-Length", strconv.Itoa(len(body)))

	altCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	altReq = altReq.WithContext(altCtx)

	resp, err := roundTripWithRetry("Gemini-alt", altReq, body, ctx, 1)
	if err != nil || resp == nil || resp.Body == nil {
		log.Printf("[Gemini] catalog cross-check on %s failed: %v", altHost, err)
		return nil
	}
	defer resp.Body.Close()
	altBody, readErr := io.ReadAll(resp.Body)
	if readErr != nil || resp.StatusCode != http.StatusOK {
		log.Printf("[Gemini] catalog cross-check on %s: status=%d err=%v", altHost, resp.StatusCode, readErr)
		return nil
	}
	snap, perr := parseCatalog(altBody)
	if perr != nil {
		log.Printf("[Gemini] catalog cross-check on %s: unparsable body: %v", altHost, perr)
		return nil
	}
	log.Printf("[Gemini] catalog probe on %s: %d models", altHost, snap.modelCount())
	return snap
}

// richestCatalog samples the catalog a few more times and returns the fullest
// answer. Google picks a rollout bucket per request, so one shrunken answer says
// nothing about the account's entitlements; a retry on the same host often lands
// in a full bucket, and the other endpoint is answered by a different shard
// entirely. Sampling only happens on a cold start, on a suspicious shrink, or on
// the periodic widen — never on a stable refresh.
func (h *GeminiHandler) richestCatalog(ctx *goproxy.ProxyCtx, r *http.Request, body []byte, primary *catalogSnapshot) (*catalogSnapshot, *catalogSnapshot) {
	best := primary
	var discarded *catalogSnapshot
	hosts := make([]string, 0, catalogExtraSamples+1)
	for i := 0; i < catalogExtraSamples; i++ {
		hosts = append(hosts, r.URL.Host)
	}
	hosts = append(hosts, alternateCatalogHost(r.URL.Host))
	for _, host := range hosts {
		candidate := h.probeCatalog(ctx, r, body, host)
		if candidate == nil {
			continue
		}
		if candidate.modelCount() > best.modelCount() {
			log.Printf("[Gemini] fetchAvailableModels: probe on %s is fuller (%d > %d models), adopting it",
				host, candidate.modelCount(), best.modelCount())
			best, discarded = candidate, best
		} else {
			discarded = candidate
		}
	}
	return best, discarded
}

// summarizeAvailableModels parses a fetchAvailableModels response body and
// returns a compact "modelId => displayName" list for logging. Falls back to a
// truncated raw dump if the body cannot be parsed.
func summarizeAvailableModels(data []byte) string {
	var payload struct {
		Models map[string]struct {
			DisplayName string `json:"displayName"`
		} `json:"models"`
	}
	if err := json.Unmarshal(data, &payload); err != nil || payload.Models == nil {
		return truncateForLog(data, 2000)
	}

	var keys []string
	for id := range payload.Models {
		keys = append(keys, id)
	}
	sort.Strings(keys)

	var b strings.Builder
	b.WriteString("[" + strconv.Itoa(len(keys)) + "]")
	for _, id := range keys {
		name := payload.Models[id].DisplayName
		if name == "" {
			name = "-"
		}
		b.WriteString(" " + id + "=" + name + ";")
	}
	return b.String()
}

// truncateForLog truncates a byte slice to at most max bytes for logging.
func truncateForLog(data []byte, max int) string {
	if len(data) <= max {
		return string(data)
	}
	return string(data[:max]) + "...(truncated)"
}

func (h *GeminiHandler) handleNonStreamRequest(
	r *http.Request,
	ctx context.Context,
	p provider.Provider,
	req *provider.ProviderRequest,
	t translator.Translator,
	sourceModel string,
) (*http.Request, *http.Response) {
	resp, err := p.SendRequest(ctx, req)
	if err != nil {
		log.Printf("[Gemini] Provider error: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream provider error")
	}

	geminiRespBytes, err := t.TranslateResponse(resp, sourceModel)
	if err != nil {
		log.Printf("[Gemini] Response translation failed: %v", err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusInternalServerError, "Translation error")
	}

	return r, &http.Response{
		StatusCode: http.StatusOK,
		ProtoMajor: 1,
		ProtoMinor: 1,
		Header:     make(http.Header),
		Body:       io.NopCloser(bytes.NewBuffer(geminiRespBytes)),
		Request:    r,
	}
}

func (h *GeminiHandler) handleStreamRequest(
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
		log.Printf("[Gemini] Provider stream error: %v", err)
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
				log.Printf("[Gemini] timing: upstream=%v first=%v total=%v", upstreamDur, firstDur, total)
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
					log.Printf("[Gemini] Stream error: %v", chunk.Error)
					return
				}

				if firstDur == 0 && (chunk.Delta != "" || len(chunk.ToolCalls) > 0) {
					firstDur = time.Since(streamStart)
				}

				if chunk.Usage != nil {
					state.PromptTokens = chunk.Usage.PromptTokens
					state.CompletionTokens = chunk.Usage.CompletionTokens
				}

				events, err := t.TranslateStreamChunk(&chunk, sourceModel, state)
				if err != nil {
					log.Printf("[Gemini] Chunk translation failed: %v", err)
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

func (h *GeminiHandler) extractModelFromBody(body []byte) string {
	// Try top-level "model" field (Cloud Code wrapped format)
	var detect struct {
		Model string `json:"model"`
	}
	if err := json.Unmarshal(body, &detect); err == nil && detect.Model != "" {
		return detect.Model
	}

	// Try nested "request.model" (alternative wrapped format)
	var wrapped struct {
		Request struct {
			Model string `json:"model"`
		} `json:"request"`
	}
	if err := json.Unmarshal(body, &wrapped); err == nil && wrapped.Request.Model != "" {
		return wrapped.Request.Model
	}

	return ""
}

// substituteGeminiModel rewrites the "model" field of a Gemini (Cloud Code wrapped)
// request body to targetModel. Handles both top-level "model" and nested
// "request.model" formats. Returns nil if the body cannot be parsed or the model
// field is not found (caller should pass through unchanged).
func substituteGeminiModel(body []byte, targetModel string) []byte {
	var raw map[string]interface{}
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil
	}

	modified := false

	// Top-level model field (Cloud Code wrapped format: {"model": "...", "request": {...}})
	if _, ok := raw["model"].(string); ok {
		raw["model"] = targetModel
		modified = true
	}

	// Nested request.model field
	if req, ok := raw["request"].(map[string]interface{}); ok {
		if _, ok := req["model"].(string); ok {
			req["model"] = targetModel
			modified = true
		}
	}

	if !modified {
		return nil
	}

	patched, err := json.Marshal(raw)
	if err != nil {
		return nil
	}
	return patched
}

// SentinelThoughtSignature is Google's official sentinel token to bypass validation
// when importing conversation history with function calls lacking thought signatures.
const SentinelThoughtSignature = "skip_thought_signature_validator"

// ensureThoughtSignatures scans the request body for any model turns containing
// functionCall parts that lack a thought_signature. If any are found, it injects
// Google's official sentinel value "skip_thought_signature_validator" to prevent
// HTTP 400 Bad Request errors when switching from third-party models to Gemini thinking models.
func ensureThoughtSignatures(body []byte) []byte {
	var raw map[string]interface{}
	if err := json.Unmarshal(body, &raw); err != nil {
		return body
	}

	var contents []interface{}
	// Check if wrapped in "request" (Cloud Code PA format: {"model": "...", "request": {"contents": [...]}})
	if reqMap, ok := raw["request"].(map[string]interface{}); ok {
		if c, ok := reqMap["contents"].([]interface{}); ok {
			contents = c
		}
	}
	// Direct Gemini format
	if contents == nil {
		if c, ok := raw["contents"].([]interface{}); ok {
			contents = c
		}
	}

	if len(contents) == 0 {
		return body
	}

	modifiedCount := 0
	for _, item := range contents {
		turn, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		role, _ := turn["role"].(string)
		if role != "model" {
			continue
		}
		parts, ok := turn["parts"].([]interface{})
		if !ok {
			continue
		}
		for _, p := range parts {
			partMap, ok := p.(map[string]interface{})
			if !ok {
				continue
			}
			if partMap["functionCall"] == nil {
				continue
			}
			sig1, _ := partMap["thought_signature"].(string)
			sig2, _ := partMap["thoughtSignature"].(string)
			if sig1 == "" && sig2 == "" {
				partMap["thought_signature"] = SentinelThoughtSignature
				delete(partMap, "thoughtSignature")
				modifiedCount++
			} else if sig2 != "" && sig1 == "" {
				partMap["thought_signature"] = sig2
				delete(partMap, "thoughtSignature")
				modifiedCount++
			} else if sig1 != "" && sig2 != "" {
				delete(partMap, "thoughtSignature")
				modifiedCount++
			}
		}
	}

	if modifiedCount == 0 {
		return body
	}

	patched, err := json.Marshal(raw)
	if err != nil {
		return body
	}
	log.Printf("[Gemini] Injected %s into %d functionCall part(s) lacking thought signature",
		SentinelThoughtSignature, modifiedCount)
	return patched
}

// rc 返回当前路由配置快照。SIGHUP 热重载会原子替换指针，
// 因此每次请求都重新 Load，避免一直持着旧配置。
func (h *GeminiHandler) rc() *config.RoutingConfig {
	return h.routingConfig.Load()
}
