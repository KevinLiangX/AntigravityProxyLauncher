package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/config"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/handler"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/provider"
	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/translator"
	"github.com/elazarl/goproxy"
	"github.com/joho/godotenv"
)

// defaultMitmHosts lists domains that should be MITM-intercepted for model routing.
// These can be overridden via the mitm_hosts field in proxy_config.json.
// 只做精确匹配与子域匹配（见 shouldMitm），所以每个真实会被访问的主机都要写明。
// `daily-cloudcode-pa.googleapis.com` 必须单独列：它是 `daily-` 前缀的同一层标签，
// 不是 `cloudcode-pa.googleapis.com` 的子域，靠后缀匹配不到。
var defaultMitmHosts = []string{
	"api.openai.com",
	"api.anthropic.com",
	"generativelanguage.googleapis.com",
	"cloudcode-pa.googleapis.com",
	"daily-cloudcode-pa.googleapis.com",
}

// mitmHosts is loaded from proxy_config.json at startup, falling back to defaults.
var mitmHosts []string

func loadMitmHosts() {
	mitmHosts = defaultMitmHosts
	hosts := config.LoadMitmHosts()
	if len(hosts) > 0 {
		mitmHosts = hosts
		log.Printf("[MITM] Loaded %d custom MITM hosts from config", len(hosts))
	}
}

// shouldMitm returns true if the host (host:port or bare host) should be MITM'd.
func shouldMitm(host string) bool {
	// Strip port if present
	h := host
	if colonIdx := strings.LastIndex(host, ":"); colonIdx != -1 {
		h = host[:colonIdx]
	}
	for _, mh := range mitmHosts {
		// 只接受精确匹配与子域匹配。曾经用 strings.Contains，导致
		// `api.openai.com.attacker.example` 这类主机名也会被解包。
		if h == mh || strings.HasSuffix(h, "."+mh) {
			return true
		}
	}
	return false
}

// conditionalMitm returns a goproxy FuncHttpsHandler that only MITMs
// hosts in the mitmHosts list, tunneling everything else transparently.
func conditionalMitm() goproxy.FuncHttpsHandler {
	var (
		mu         sync.Mutex
		connectMap = make(map[string]uint64)
	)
	return func(host string, ctx *goproxy.ProxyCtx) (*goproxy.ConnectAction, string) {
		if shouldMitm(host) {
			mu.Lock()
			connectMap[host]++
			count := connectMap[host]
			mu.Unlock()

			if count == 1 || count%50 == 0 {
				log.Printf("[CONNECT] MITM intercept: %s (total: %d)", host, count)
			} else if os.Getenv("MITM_DEBUG") == "true" {
				log.Printf("[CONNECT] MITM intercept: %s (total: %d)", host, count)
			}
			action := goproxy.MitmConnect
			if mitmCAConfig != nil {
				action.TLSConfig = mitmCAConfig
			}
			return action, host
		}
		log.Printf("[CONNECT] Tunnel passthrough: %s", host)
		return goproxy.OkConnect, host
	}
}

func main() {
	// Ensure data dir exists (may be needed before logging writes)
	_ = os.MkdirAll(os.Getenv("HOME")+"/.config/antigravity", 0755)

	// Setup logging with rotation: max 10 MB, keep one backup
	logFile := openLogFile(os.Getenv("HOME") + "/.config/antigravity/mitm_proxy.log")
	if logFile != nil {
		log.SetOutput(io.MultiWriter(logFile, os.Stderr))
	} else {
		log.SetOutput(os.Stderr)
		log.Println("[Warning] Log file unavailable, logging to stderr only")
	}
	log.Println("=== MITM Proxy Starting ===")

	// Load MITM hosts from config (with defaults)
	loadMitmHosts()

	_ = godotenv.Load()

	// Load proxy_config.json to check model_routing_enabled
	if !config.IsModelRoutingEnabled() {
		log.Println("[MITM] model_routing_enabled is false, running in passthrough mode only")
		runPassthroughOnly()
		return
	}

	// Initialize registries
	providerRegistry := provider.NewRegistry()
	translatorRegistry := translator.NewRegistry()
	handlerRegistry := handler.NewRegistry()

	// Register provider factories
	provider.RegisterOpenAIProvider(providerRegistry)

	// Register translators
	translator.RegisterAnthropicToOpenAI(translatorRegistry)
	translator.RegisterGeminiToOpenAI(translatorRegistry)
	translator.RegisterOpenAIToOpenAI(translatorRegistry)

	// Load configuration
	modelRouting := config.LoadModelRouting()
	if len(modelRouting.Providers) == 0 {
		log.Println("[MITM] No routing config found, running in passthrough mode")
		runPassthroughOnly()
		return
	}

	// Create providers from config
	providerConfigs := modelRouting.ToProviderConfigs()
	providerRegistry.LoadProvidersFromConfig(providerConfigs)

	// Sync provider model lists (including models auto-fetched at startup via
	// options.auto_models) back into the routing config so direct model matching
	// and the /v1/models listing reflect runtime-fetched models.
	for i := range modelRouting.Providers {
		p := &modelRouting.Providers[i]
		if !p.Enabled {
			continue
		}
		if inst, err := providerRegistry.GetProvider(p.ID); err == nil {
			p.Models = inst.SupportedModels()
		}
	}

	// Create routing config for handlers.
	// 用 atomic.Pointer 持有：SIGHUP 热重载时整份替换，请求侧无需重启进程即可读到新规则。
	routingConfig := modelRouting.ToHandlerRoutingConfig()
	var routingPtr atomic.Pointer[config.RoutingConfig]
	routingPtr.Store(&routingConfig)

	// Register handlers
	handlerRegistry.Register(handler.NewAnthropicHandler(providerRegistry, translatorRegistry, &routingPtr))
	handlerRegistry.Register(handler.NewGeminiHandler(providerRegistry, translatorRegistry, &routingPtr))
	handlerRegistry.Register(handler.NewOpenAIHandler(providerRegistry, translatorRegistry, &routingPtr))

	// SIGHUP = 热重载模型路由配置（Launcher 保存路由规则时发这个信号）。
	go watchRoutingReload(providerRegistry, &routingPtr)

	// Create proxy server
	proxy := goproxy.NewProxyHttpServer()
	proxy.Verbose = false
	// goproxy defaults its own Logger to log.New(os.Stderr, ...), which bypasses
	// log.SetOutput above: every WARN (e.g. "Cannot write response from mitm'd
	// client: unexpected EOF", i.e. a stream the upstream truncated mid-flight)
	// used to reach only stderr and never ~/.config/antigravity/mitm_proxy.log.
	proxy.Logger = log.Default()

	configureOutbound(proxy)

	// 决定实际生效的 CA（默认仍是 goproxy 内置；自签见 ca_selfsigned.go）
	activeCA = applyCA()
	if activeCA.Warning != "" {
		log.Printf("[MITM] CA warning: %s", activeCA.Warning)
	}

	// 导出当前生效的 CA 证书：Launcher 会把它合并进 combined_ca.pem，
	// 再通过 LSEnvironment 的 SSL_CERT_FILE 交给目标进程。
	goproxyCA := os.Getenv("GOPROXY_CA_PATH")
	if goproxyCA == "" {
		// 必须跟随 ANTIGRAVITY_CONFIG_DIR：测试/多实例场景下按 HOME 写会把
		// 临时 CA 覆盖到真实安装目录的信任库来源上。
		goproxyCA = filepath.Join(caConfigDir(), "goproxy_ca.pem")
	}
	if err := os.WriteFile(goproxyCA, activeCACertPEM, 0644); err != nil {
		log.Printf("[MITM] 导出 CA 失败 %s: %v", goproxyCA, err)
	} else {
		activeCA.CertPath = goproxyCA
	}
	fp := activeCA.SHA256
	if len(fp) > 16 {
		fp = fp[:16]
	}
	log.Printf("[MITM] CA in use: source=%s sha256=%s exported=%s", activeCA.Source, fp, goproxyCA)

	// Handle CONNECT requests — only MITM AI API domains, tunnel everything else
	proxy.OnRequest().HandleConnect(conditionalMitm())

	// Log response errors
	proxy.OnResponse().DoFunc(func(resp *http.Response, ctx *goproxy.ProxyCtx) *http.Response {
		if resp != nil && resp.StatusCode >= 400 {
			// 客户端已经放弃的请求单独记：它从没看到这个状态码，算进错误率只会淹没真实故障。
			// 判据以 handler 打的标记为准——goproxy 里 req 会被多次 clone，
			// 用 ctx.Req.Context().Err() 判断并不可靠（实测标记前一律落进 RESP-ERR）。
			if resp.Header.Get(handler.CanceledMarkerHeader) != "" {
				resp.Header.Del(handler.CanceledMarkerHeader)
				log.Printf("[RESP-CANCEL] %s %s → %d (client gone, excluded from errors)",
					ctx.Req.Method, ctx.Req.URL.String(), resp.StatusCode)
			} else {
				log.Printf("[RESP-ERR] %s %s → %d", ctx.Req.Method, ctx.Req.URL.String(), resp.StatusCode)
			}
		}
		return resp
	})

	// Main request handler
	proxy.OnRequest().DoFunc(
		func(r *http.Request, ctx *goproxy.ProxyCtx) (*http.Request, *http.Response) {
			if r.URL == nil {
				return r, nil
			}

			// Find matching handler
			h := handlerRegistry.FindHandler(r)
			if h != nil {
				return h.Handle(r, ctx)
			}

			// No handler matched, pass through
			return r, nil
		})

	// 必须注册在上面的业务 handler 之后：goproxy 命中 handler 就停止遍历，
	// 所以这里只会看到「真正交给 goproxy 转发」的请求，正好是需要归因的那批。
	installUpstreamObservation(proxy, upstreamResponseHeaderTimeout)

	// Read port from env or default
	port := os.Getenv("MITM_PROXY_PORT")
	if port == "" {
		port = "18081"
	}

	// Wrap proxy for both CONNECT and direct POST
	// Wrap proxy for both CONNECT (forward proxy) and direct POST (reverse proxy).
	// The proxyWrapper enables external clients (e.g. Claude Code pointing
	// ANTHROPIC_BASE_URL / OpenAI base URL at this host:port) to use model routing.
	proxyWrapper := &proxyWrapper{
		goproxy:          proxy,
		handlerRegistry:  handlerRegistry,
		providerRegistry: providerRegistry,
	}

	// Create server with timeouts
	// WriteTimeout=0 for SSE streams (AI responses can exceed 5 minutes).
	// Per-request timeouts are handled by context.WithTimeout in handlers.
	server := &http.Server{
		Addr:         "0.0.0.0:" + port,
		Handler:      proxyWrapper,
		ReadTimeout:  60 * time.Second,
		WriteTimeout: 0, // SSE streams have no fixed duration
		IdleTimeout:  120 * time.Second,
	}

	// Graceful shutdown goroutine
	go func() {
		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
		sig := <-sigCh
		log.Printf("[MITM] Received signal %v, shutting down gracefully...", sig)
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		server.Shutdown(ctx)
	}()

	listener, err := net.Listen("tcp4", "0.0.0.0:"+port)
	if err != nil {
		log.Fatalf("[MITM] Failed to listen on 0.0.0.0:%s: %v", port, err)
	}
	log.Println("=================================================")
	log.Printf("Antigravity MITM Gateway is running on 0.0.0.0:%s (IPv4)", port)
	log.Println("Intercepting Anthropic, Google & OpenAI API requests...")
	log.Println("=================================================")

	if err := server.Serve(listener); err != http.ErrServerClosed {
		log.Fatalf("[MITM] Server error: %v", err)
	}
	log.Println("[MITM] Server shut down gracefully")
}

// configureOutbound wires the gateway's outbound transport from the resolved
// upstream proxy. Both the model-routing and passthrough modes use it, so a
// SOCKS5/HTTP mismatch behaves the same way (and is logged the same way).
func configureOutbound(proxy *goproxy.ProxyHttpServer) {
	upstream := config.LoadUpstreamProxy()
	transport, err := newUpstreamTransport(upstream.Type, upstream.Address())
	if err != nil {
		log.Printf("[Warning] Failed to create %s upstream transport for %s: %v, using direct connection",
			upstream.Type, upstream.Address(), err)
		return
	}

	// provider / handler 走 http.DefaultTransport：这些请求我们自己发起，
	// 可以直接套一层 RoundTripper 观测（goproxy 的 Tr 字段是具体类型，包不了）。
	http.DefaultTransport = newObservingTransport(transport, upstreamResponseHeaderTimeout)
	proxy.Tr = transport

	// goproxy tunnels non-MITM CONNECT traffic itself; http.Transport.Proxy is
	// not consulted there, so HTTP(S) upstreams also need a CONNECT dialer.
	if upstream.Type == "http" || upstream.Type == "https" {
		proxy.ConnectDial = newHTTPConnectDialer(upstream.Type, upstream.Address())
	}

	log.Printf("[MITM] Outbound connections routed through %s: %s (dial=%v tls=%v header=%v)",
		strings.ToUpper(upstream.Type), upstream.Address(),
		socks5DialTimeout, upstreamTLSHandshakeTimeout, upstreamResponseHeaderTimeout)
}

// runPassthroughOnly runs the proxy without model routing
// watchRoutingReload 监听 SIGHUP 并热重载模型路由配置。
// 这样 Launcher 保存路由规则时不必重启网关，正在进行的 SSE 流不会被切断。
func watchRoutingReload(pr *provider.Registry, ptr *atomic.Pointer[config.RoutingConfig]) {
	reloadCh := make(chan os.Signal, 1)
	signal.Notify(reloadCh, syscall.SIGHUP)
	for range reloadCh {
		if err := applyRoutingConfig(pr, ptr); err != nil {
			log.Printf("[MITM] SIGHUP reload failed: %v (keeping previous routing)", err)
			continue
		}
		log.Printf("[MITM] routing config hot-reloaded (no restart)")
	}
}

// applyRoutingConfig 读取磁盘上的路由配置并原子替换 provider 集合与路由规则。
// 任一步失败都保留旧配置，避免把正在服务的网关打成半死状态。
func applyRoutingConfig(pr *provider.Registry, ptr *atomic.Pointer[config.RoutingConfig]) error {
	modelRouting := config.LoadModelRouting()
	if len(modelRouting.Providers) == 0 {
		return fmt.Errorf("routing config is empty")
	}

	pr.ReplaceProvidersFromConfig(modelRouting.ToProviderConfigs())

	for i := range modelRouting.Providers {
		p := &modelRouting.Providers[i]
		if !p.Enabled {
			continue
		}
		if inst, err := pr.GetProvider(p.ID); err == nil {
			p.Models = inst.SupportedModels()
		}
	}

	rc := modelRouting.ToHandlerRoutingConfig()
	ptr.Store(&rc)
	return nil
}

func runPassthroughOnly() {
	proxy := goproxy.NewProxyHttpServer()
	proxy.Verbose = false
	proxy.Logger = log.Default()

	configureOutbound(proxy)

	// Passthrough mode: tunnel all CONNECT requests without interception
	proxy.OnRequest().HandleConnect(goproxy.FuncHttpsHandler(func(host string, ctx *goproxy.ProxyCtx) (*goproxy.ConnectAction, string) {
		return goproxy.OkConnect, host
	}))

	port := os.Getenv("MITM_PROXY_PORT")
	if port == "" {
		port = "18081"
	}

	server := &http.Server{
		Addr:         "0.0.0.0:" + port,
		Handler:      proxy,
		ReadTimeout:  30 * time.Second,
		WriteTimeout: 0,
		IdleTimeout:  120 * time.Second,
	}

	// 透传模式下没有路由配置可重载，SIGHUP 必须显式忽略：
	// Unix 默认行为是终止进程，而 Launcher 保存路由规则时会发 SIGHUP，
	// 那会把正在透传的网关直接杀掉。
	signal.Ignore(syscall.SIGHUP)

	go func() {
		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
		<-sigCh
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		server.Shutdown(ctx)
	}()

	listener, err := net.Listen("tcp4", "0.0.0.0:"+port)
	if err != nil {
		log.Fatalf("[MITM] Failed to listen (passthrough) on 0.0.0.0:%s: %v", port, err)
	}
	log.Println("=================================================")
	log.Printf("Antigravity MITM Gateway (passthrough) is running on 0.0.0.0:%s (IPv4)", port)
	log.Println("=================================================")

	if err := server.Serve(listener); err != http.ErrServerClosed {
		log.Fatalf("[MITM] Server error: %v", err)
	}
}

// openLogFile opens a log file with rotation: if the file exceeds 10 MB,
// it is renamed to .1 (overwriting any previous backup) and a new file is created.
// proxyWrapper handles both forward proxy (CONNECT) and reverse proxy
// (direct POST from external clients, e.g. Claude Code with ANTHROPIC_BASE_URL
// or OpenAI base URL pointing here). This is what enables external access.
type proxyWrapper struct {
	goproxy          *goproxy.ProxyHttpServer
	handlerRegistry  *handler.Registry
	providerRegistry *provider.Registry
}

const healthPath = "/__agl/health"

// processStart 用于健康检查里报告 uptime。
var processStart = time.Now()

func (w *proxyWrapper) ServeHTTP(rw http.ResponseWriter, r *http.Request) {
	// 控制接口：网关监听 0.0.0.0（局域网可当代理用），所以这里只放行回环来源。
	if r.URL.Path == healthPath {
		if !isLoopbackRemote(r.RemoteAddr) {
			http.Error(rw, "forbidden", http.StatusForbidden)
			return
		}
		w.handleHealth(rw)
		return
	}

	// Handle direct reverse-proxy API calls (non-CONNECT)
	if r.Method != "CONNECT" {
		// 1. Return OpenAI-compatible model list for GET /v1/models or GET /models
		if r.Method == "GET" && (r.URL.Path == "/v1/models" || r.URL.Path == "/models") {
			w.handleModelsList(rw, r)
			return
		}

		// 2. Set Host hint based on request path if not already set
		path := r.URL.Path
		if strings.Contains(path, "messages") {
			r.URL.Host = "api.anthropic.com"
			r.URL.Scheme = "https"
		} else if strings.Contains(path, "generateContent") || strings.Contains(path, "v1beta") {
			r.URL.Host = "generativelanguage.googleapis.com"
			r.URL.Scheme = "https"
		} else {
			// Default to OpenAI (e.g. /v1/chat/completions or /chat/completions)
			r.URL.Host = "api.openai.com"
			r.URL.Scheme = "https"
		}

		h := w.handlerRegistry.FindHandler(r)
		if h != nil {
			log.Printf("[ReverseProxy] Direct API call: %s %s -> %s", r.Method, r.URL.Path, h.Name())
			r.Header.Set(handler.ExternalAPIHeader, "1")
			// handler 内部会用到 ctx.Proxy.Tr（goproxy/ctx.go:51 的 RoundTrip 回退），
			// 只填 Req 会让反向代理分支直接 panic。
			ctx := &goproxy.ProxyCtx{Req: r, Proxy: w.goproxy}
			_, resp := h.Handle(r, ctx)
			if resp != nil {
				for k, v := range resp.Header {
					rw.Header()[k] = v
				}
				rw.WriteHeader(resp.StatusCode)
				if resp.Body != nil {
					streamCopyWithFlush(rw, resp.Body)
					resp.Body.Close()
				}
				return
			}
			rw.WriteHeader(http.StatusBadGateway)
			rw.Header().Set("Content-Type", "application/json")
			rw.Write([]byte(`{"error": {"message": "No route matched for model mapping"}}`))
			return
		}
		log.Printf("[ReverseProxy] No handler for: %s %s", r.Method, r.URL.Path)
		rw.WriteHeader(http.StatusNotFound)
		rw.Header().Set("Content-Type", "application/json")
		rw.Write([]byte(`{"error": {"message": "No handler found for path"}}`))
		return
	}

	// Default: use goproxy for forward proxy (CONNECT) requests
	w.goproxy.ServeHTTP(rw, r)
}

// streamCopyWithFlush 把上游响应体逐块转发给客户端，并在每块之后 Flush。
//
// 直接 io.Copy 会把 SSE 事件堆在 net/http 的 4KB 缓冲里，直到攒满或 handler
// 返回才发出去：客户端于是收不到增量输出，表现为"卡一会儿再整段吐出来"，
// 短回答甚至会在结束瞬间一次到达。流式接口必须显式 Flush。
func streamCopyWithFlush(rw http.ResponseWriter, body io.Reader) {
	flusher, canFlush := rw.(http.Flusher)
	buf := make([]byte, 32*1024)
	for {
		n, readErr := body.Read(buf)
		if n > 0 {
			if _, writeErr := rw.Write(buf[:n]); writeErr != nil {
				return
			}
			if canFlush {
				flusher.Flush()
			}
		}
		if readErr != nil {
			return
		}
	}
}

// isLoopbackRemote 判断请求来源是否为本机回环地址。
func isLoopbackRemote(remoteAddr string) bool {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = remoteAddr
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// handleHealth 报告网关可自检的事实：监听、白名单、路由开关、规则与 provider 数量。
// 只读、不触发任何上游请求，供 Launcher 与脚本探活（替代"端口通就算活着"）。
func (w *proxyWrapper) handleHealth(rw http.ResponseWriter) {
	routing := config.LoadModelRouting()

	hosts := mitmHosts
	if len(hosts) == 0 {
		hosts = defaultMitmHosts
	}

	payload := map[string]any{
		"status":                "ok",
		"pid":                   os.Getpid(),
		"uptime_seconds":        int(time.Since(processStart).Seconds()),
		"listen":                "0.0.0.0:" + currentPort(),
		"mitm_hosts":            hosts,
		"model_routing_enabled": config.IsModelRoutingEnabled(),
		"routing_rules":         countRules(routing),
		"providers":             countProviders(routing),
		"upstream":              upstreamSummary(),
		"ca":                    activeCA,
	}

	rw.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(rw).Encode(payload)
}

func countRules(routing *config.ModelRouting) int {
	if routing == nil {
		return 0
	}
	return len(routing.Rules)
}

func countProviders(routing *config.ModelRouting) int {
	if routing == nil {
		return 0
	}
	return len(routing.Providers)
}

// upstreamSummary 只暴露类型与地址，绝不回显凭据。
func upstreamSummary() string {
	for _, key := range []string{"UPSTREAM_PROXY", "SOCKS5_PROXY"} {
		if raw := strings.TrimSpace(os.Getenv(key)); raw != "" {
			if u, err := url.Parse(raw); err == nil && u.Host != "" {
				return u.Scheme + "://" + u.Host
			}
			return "configured"
		}
	}
	return "direct"
}

// currentPort 与启动时使用的端口保持一致，便于探活核对。
func currentPort() string {
	if port := os.Getenv("MITM_PROXY_PORT"); port != "" {
		return port
	}
	return "18081"
}

func (w *proxyWrapper) handleModelsList(rw http.ResponseWriter, r *http.Request) {
	modelRouting := config.LoadModelRouting()
	modelSet := make(map[string]bool)

	// Collect models from enabled providers (e.g. CodeBuddy). Prefer the live
	// provider instance so models auto-fetched at startup (options.auto_models)
	// are reflected here too.
	for _, p := range modelRouting.Providers {
		if p.Enabled {
			models := p.Models
			if inst, err := w.providerRegistry.GetProvider(p.ID); err == nil {
				models = inst.SupportedModels()
			}
			for _, m := range models {
				modelSet[m] = true
			}
		}
	}
	// Collect source models from enabled routing rules
	for _, rule := range modelRouting.Rules {
		if rule.Enabled && rule.SourceModelPattern != "" {
			modelSet[rule.SourceModelPattern] = true
		}
	}

	type ModelItem struct {
		ID      string `json:"id"`
		Object  string `json:"object"`
		Created int64  `json:"created"`
		OwnedBy string `json:"owned_by"`
	}
	type ModelsResponse struct {
		Object string      `json:"object"`
		Data   []ModelItem `json:"data"`
	}

	var items []ModelItem
	now := time.Now().Unix()
	for m := range modelSet {
		items = append(items, ModelItem{
			ID:      m,
			Object:  "model",
			Created: now,
			OwnedBy: "antigravity",
		})
	}

	rw.Header().Set("Content-Type", "application/json")
	rw.WriteHeader(http.StatusOK)
	json.NewEncoder(rw).Encode(ModelsResponse{
		Object: "list",
		Data:   items,
	})
}

func openLogFile(path string) *os.File {
	const maxSize = 10 * 1024 * 1024

	if info, err := os.Stat(path); err == nil && info.Size() > maxSize {
		backup := path + ".1"
		os.Remove(backup)
		os.Rename(path, backup)
	}

	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644)
	if err != nil {
		log.Printf("[Warning] Cannot open log file %s: %v", path, err)
		return nil
	}
	return f
}
