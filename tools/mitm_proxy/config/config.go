package config

import (
	"encoding/json"
	"log"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"

	"github.com/KevinLiangX/AntigravityProxyLauncher/mitm_proxy/provider"
)

// LLMRouterSpecialID is the special target_provider_id that triggers LLMRouter routing.
const LLMRouterSpecialID = "llm_router"

// GeminiBuiltinProviderID is the special target_provider_id that routes the request
// to the app's built-in Gemini backend (passthrough with model substitution).
// The request keeps the original Google authentication and Gemini wrapped format;
// no third-party provider config or API key is required.
const GeminiBuiltinProviderID = "gemini_builtin"

// ProviderEntry describes a single AI provider for routing configuration.
type ProviderEntry struct {
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	Type        string            `json:"type"`
	Enabled     bool              `json:"enabled"`
	ApiEndpoint string            `json:"api_endpoint"`
	ApiKey      string            `json:"api_key"`
	Models      []string          `json:"models"`
	Options     map[string]string `json:"options,omitempty"`
}

// RoutingRule maps a source model to a target provider+model.
// When TargetProviderID == "llm_router", the request enters the LLMRouter
// keyword-based routing subsystem instead of going to a fixed model.
type RoutingRule struct {
	SourceModelPattern string `json:"source_model_pattern"`
	SourceType         string `json:"source_type,omitempty"`
	TargetModel        string `json:"target_model"`
	TargetProviderID   string `json:"target_provider_id"`
	Enabled            bool   `json:"enabled"`
	Priority           int    `json:"priority,omitempty"`
	// Options carries per-rule knobs. The context-window keys
	// ("context_window", "max_output_tokens") make the client's model catalog
	// advertise the routed model's real window; see handler/model_window.go.
	Options map[string]string `json:"options,omitempty"`
}

// LLMRouterRule defines a keyword-based routing rule within the LLMRouter.
type LLMRouterRule struct {
	Keywords  []string `json:"keywords"`
	MatchMode string   `json:"match_mode,omitempty"` // "any" (default) or "all"
	// Tier 让规则按"结构事实档位"命中，而不是按关键词。
	// 取值见 routing_signals.go 的 RouteTier：cheap / mid / strong / long / vision。
	// 与 Keywords 互斥：带 Tier 的规则不参与关键词匹配。
	Tier             string `json:"tier,omitempty"`
	TargetModel      string `json:"target_model"`
	TargetProviderID string `json:"target_provider_id"`
	Enabled          bool   `json:"enabled"`
}

// LLMRouterConfig holds the LLMRouter configuration.
// The Enabled field is only used by the UI to control visibility of the
// LLMRouter config section; at runtime, once a routing rule targets
// "llm_router", the LLMRouter is implicitly active.
type LLMRouterConfig struct {
	Enabled           bool            `json:"enabled"`
	DefaultModel      string          `json:"default_model"`
	DefaultProviderID string          `json:"default_provider_id"`
	Rules             []LLMRouterRule `json:"rules"`
}

// ModelRouting holds the complete routing configuration.
type ModelRouting struct {
	Version   string           `json:"version"`
	Providers []ProviderEntry  `json:"providers"`
	Rules     []RoutingRule    `json:"routing_rules"`
	LLMRouter *LLMRouterConfig `json:"llm_router,omitempty"`
}

// RoutingConfig holds routing rules and provider entries for handler usage.
type RoutingConfig struct {
	Rules     []RoutingRule
	Providers []ProviderEntry
	LLMRouter *LLMRouterConfig
}

// FindMatchingRule finds the first enabled rule matching the given model name and optional source type.
// If sourceType is non-empty, only rules with a matching source_type (or empty source_type as wildcard) are considered.
// Matches by exact model name first, then by source_model_pattern substring.
func (c *RoutingConfig) FindMatchingRule(model string, sourceType string) *RoutingRule {
	modelLower := strings.ToLower(model)
	// First pass: exact match on model name (enabled only, filtered by source_type)
	for i := range c.Rules {
		if c.Rules[i].SourceModelPattern == "" {
			continue
		}
		if !c.Rules[i].Enabled {
			continue
		}
		if !ruleMatchesSourceType(c.Rules[i], sourceType) {
			continue
		}
		if strings.ToLower(c.Rules[i].SourceModelPattern) == modelLower {
			return &c.Rules[i]
		}
	}
	// Second pass: substring match (enabled only, filtered by source_type)
	for i := range c.Rules {
		if c.Rules[i].SourceModelPattern == "" {
			continue
		}
		if !c.Rules[i].Enabled {
			continue
		}
		if !ruleMatchesSourceType(c.Rules[i], sourceType) {
			continue
		}
		if strings.Contains(modelLower, strings.ToLower(c.Rules[i].SourceModelPattern)) {
			return &c.Rules[i]
		}
	}
	return nil
}

// FindLLMRouterMatch matches the request content against LLMRouter keyword rules.
// Returns the matched rule, or nil if no rule matches (caller should use default).
// The LLMRouter is considered active as long as it exists — there is no runtime
// "enabled" check; the Enabled field is purely a UI concern.
func (c *RoutingConfig) FindLLMRouterMatch(content string) *LLMRouterRule {
	if c.LLMRouter == nil {
		return nil
	}
	contentLower := strings.ToLower(content)
	if contentLower == "" {
		return nil
	}
	for i := range c.LLMRouter.Rules {
		rule := &c.LLMRouter.Rules[i]
		if !rule.Enabled || len(rule.Keywords) == 0 {
			continue
		}
		mode := rule.MatchMode
		if mode == "" {
			mode = "any"
		}
		if matchKeywords(rule.Keywords, contentLower, mode) {
			return rule
		}
	}
	return nil
}

// GetLLMRouterDefault returns the default provider+model for LLMRouter.
// Returns empty strings if LLMRouter is not configured.
func (c *RoutingConfig) GetLLMRouterDefault() (providerID string, model string) {
	if c.LLMRouter == nil {
		return "", ""
	}
	return c.LLMRouter.DefaultProviderID, c.LLMRouter.DefaultModel
}

// ResolveLLMRouterTarget checks if a routing rule targets the LLMRouter.
// If it does, it resolves the actual provider+model via keyword matching
// (falling back to the LLMRouter default). If the rule targets a concrete
// provider, the original values are returned unchanged.
// gemini_builtin is honored only for Gemini-format requests: it carries the
// IDE's Google auth and Gemini wrapped format, so exposing it to OpenAI- or
// Anthropic-format clients would end in "provider not configured". Those
// formats skip such keyword matches and fall through to the default.
// Returns empty strings if LLMRouter resolution fails (no match + no default),
// signaling the caller to passthrough.
func (c *RoutingConfig) ResolveLLMRouterTarget(rule *RoutingRule, bodyBytes []byte, format string) (providerID string, model string) {
	if rule.TargetProviderID != LLMRouterSpecialID {
		return rule.TargetProviderID, rule.TargetModel
	}
	// Only match against the LATEST user message to avoid false triggers from
	// historical conversation context (e.g. a past message mentioning "CSS" or
	// "前端" would otherwise route all subsequent requests to hy3).
	// 先按"结构事实"判定档位：显式档位 > 图片 > 上下文超窗 > 范围词/设计词/琐碎词。
	// 这些是请求本身能读到的确定信息，比关键词猜测可靠，因此排在关键词路由之前。
	sig := ExtractRouteSignals(bodyBytes, format)
	// 模型名后缀（如 `claude-sonnet-5-5@strong`）是客户端显式指定档位，
	// 优先级高于任何自动判定，所以要在分类前塞进信号里。
	if modelName := extractModelName(bodyBytes); modelName != "" {
		if _, tier := ParseExplicitTier(modelName, nil); tier != "" {
			sig.ExplicitTier = tier
		}
	}
	decision := ClassifyRoute(sig)
	log.Printf("[LLMRouter] Signals: tier=%s reason=%s tokens=%d turns=%d image=%t tools=%t",
		decision.Tier, decision.Reason, sig.InputTokens, sig.HistoryTurns, sig.HasImage, sig.HasToolUse)
	if tierRule := c.FindLLMRouterTierMatch(string(decision.Tier)); tierRule != nil {
		if tierRule.TargetProviderID == GeminiBuiltinProviderID && format != "gemini" {
			log.Printf("[LLMRouter] Tier rule %q targets %s (IDE-only), skipping for %s-format request",
				decision.Tier, GeminiBuiltinProviderID, format)
		} else {
			log.Printf("[LLMRouter] Tier match %q -> provider=%s model=%s",
				decision.Tier, tierRule.TargetProviderID, tierRule.TargetModel)
			return tierRule.TargetProviderID, tierRule.TargetModel
		}
	}

	content := ExtractLatestUserContent(bodyBytes, format)
	log.Printf("[LLMRouter] Resolving target from latest user message, length=%d", len(content))
	if matched := c.FindLLMRouterMatch(content); matched != nil {
		if matched.TargetProviderID == GeminiBuiltinProviderID && format != "gemini" {
			log.Printf("[LLMRouter] Keyword match %q targets %s (IDE-only), skipping for %s-format request, using default",
				matched.Keywords, GeminiBuiltinProviderID, format)
		} else {
			log.Printf("[LLMRouter] Keyword match -> provider=%s model=%s", matched.TargetProviderID, matched.TargetModel)
			return matched.TargetProviderID, matched.TargetModel
		}
	}
	defProvider, defModel := c.GetLLMRouterDefault()
	if defProvider != "" && defModel != "" {
		log.Printf("[LLMRouter] No keyword match, using default -> provider=%s model=%s", defProvider, defModel)
	}
	return defProvider, defModel
}

// matchKeywords checks if content matches keywords by the given mode.
func matchKeywords(keywords []string, contentLower string, mode string) bool {
	flattened := make([]string, 0, len(keywords))
	for _, kw := range keywords {
		parts := strings.FieldsFunc(kw, func(r rune) bool {
			return r == ',' || r == '，' || r == '、' || r == ';' || r == '；' || r == '|' || r == '\n' || r == '\t'
		})
		for _, p := range parts {
			trimmed := strings.TrimSpace(p)
			if trimmed != "" {
				flattened = append(flattened, trimmed)
			}
		}
	}

	if len(flattened) == 0 {
		return false
	}

	for _, kw := range flattened {
		kwLower := strings.ToLower(kw)
		matched := strings.Contains(contentLower, kwLower)
		if mode == "any" && matched {
			return true
		}
		if mode == "all" && !matched {
			return false
		}
	}
	return mode == "all"
}

// ruleMatchesSourceType returns true if the rule should be considered for the given source type.
// A rule with empty SourceType acts as a wildcard and matches any source type.
// A rule with a non-empty SourceType only matches when sourceType equals it exactly.
func ruleMatchesSourceType(rule RoutingRule, sourceType string) bool {
	if sourceType == "" {
		return true // No source type filter requested, match all
	}
	if rule.SourceType == "" {
		return true // Rule has no source_type restriction, act as wildcard
	}
	return rule.SourceType == sourceType
}

// GetProvider returns a ProviderEntry by ID (only if enabled).
// When multiple entries share the same ID (different ecosystems), prefers the one with ApiKey.
func (c *RoutingConfig) GetProvider(providerID string) *ProviderEntry {
	var best *ProviderEntry
	for i := range c.Providers {
		if c.Providers[i].ID == providerID && c.Providers[i].Enabled {
			if best == nil || (c.Providers[i].ApiKey != "" && best.ApiKey == "") {
				best = &c.Providers[i]
			}
		}
	}
	return best
}

// EnabledRules returns only enabled rules.
func (c *RoutingConfig) EnabledRules() []RoutingRule {
	var result []RoutingRule
	for _, r := range c.Rules {
		if r.Enabled {
			result = append(result, r)
		}
	}
	return result
}

// EnabledProviders returns only enabled providers.
func (c *RoutingConfig) EnabledProviders() []ProviderEntry {
	var result []ProviderEntry
	for _, p := range c.Providers {
		if p.Enabled {
			result = append(result, p)
		}
	}
	return result
}

// ToProviderConfigs converts enabled routing provider entries to provider.ProviderConfig list.
func (m *ModelRouting) ToProviderConfigs() []provider.ProviderConfig {
	configs := make([]provider.ProviderConfig, 0, len(m.Providers))
	for _, p := range m.Providers {
		if !p.Enabled {
			continue
		}
		configs = append(configs, provider.ProviderConfig{
			ID:          p.ID,
			Name:        p.Name,
			Type:        p.Type,
			ApiEndpoint: p.ApiEndpoint,
			ApiKey:      p.ApiKey,
			Models:      p.Models,
			Options:     p.Options,
		})
	}
	return configs
}

// ToHandlerRoutingConfig converts to a RoutingConfig for use by handlers.
func (m *ModelRouting) ToHandlerRoutingConfig() RoutingConfig {
	return RoutingConfig{
		Rules:     m.Rules,
		Providers: m.Providers,
		LLMRouter: m.LLMRouter,
	}
}

// LoadModelRouting loads model routing configuration from ~/.config/antigravity/model_routing.json
func LoadModelRouting() *ModelRouting {
	home, err := os.UserHomeDir()
	if err != nil {
		log.Println("[Config] Cannot get home dir")
		return &ModelRouting{}
	}

	configPath := home + "/.config/antigravity/model_routing.json"
	routing := &ModelRouting{}

	data, err := os.ReadFile(configPath)
	if err != nil {
		log.Printf("[Config] Cannot read model routing config at %s: %v", configPath, err)
		return routing
	}

	if err := json.Unmarshal(data, routing); err != nil {
		log.Printf("[Config] Failed to parse model routing config: %v", err)
		return &ModelRouting{}
	}

	llmRouterRules := 0
	if routing.LLMRouter != nil {
		llmRouterRules = len(routing.LLMRouter.Rules)
	}
	log.Printf("[Config] Loaded model routing: %d providers, %d rules, llm_router=%v (%d keyword rules)",
		len(routing.Providers), len(routing.Rules), routing.LLMRouter != nil, llmRouterRules)
	return routing
}

// UpstreamProxy is the egress proxy every upstream request is dialed through.
// The gateway used to assume SOCKS5 unconditionally, so a config with
// "type": "http" looked valid in the UI but failed at dial time.
type UpstreamProxy struct {
	Type string
	Host string
	Port int
}

// Address returns host:port suitable for a dialer.
func (p UpstreamProxy) Address() string {
	return net.JoinHostPort(p.Host, strconv.Itoa(p.Port))
}

func defaultUpstreamProxy() UpstreamProxy {
	return UpstreamProxy{Type: "socks5", Host: "127.0.0.1", Port: 7897}
}

// proxyConfigPath resolves proxy_config.json the same way for every reader.
func proxyConfigPath() string {
	if configPath := os.Getenv("PROXY_CONFIG"); configPath != "" {
		return configPath
	}
	if configPath := os.Getenv("ANTIGRAVITY_CONFIG"); configPath != "" {
		return configPath
	}
	home, _ := os.UserHomeDir()
	return home + "/.config/antigravity/proxy_config.json"
}

// LoadUpstreamProxy resolves the egress endpoint. Priority:
//  1. UPSTREAM_PROXY="type://host:port" (set by the launcher)
//  2. SOCKS5_PROXY="host:port" (legacy launcher env, SOCKS5 implied)
//  3. proxy_config.json proxy.{type,host,port}
//  4. built-in default (socks5 127.0.0.1:7897)
func LoadUpstreamProxy() UpstreamProxy {
	if raw := strings.TrimSpace(os.Getenv("UPSTREAM_PROXY")); raw != "" {
		if p, ok := parseUpstreamProxy(raw); ok {
			return p
		}
		log.Printf("[Config] Ignoring invalid UPSTREAM_PROXY=%q", raw)
	}
	if raw := strings.TrimSpace(os.Getenv("SOCKS5_PROXY")); raw != "" {
		if p, ok := parseUpstreamProxy(raw); ok {
			p.Type = "socks5"
			return p
		}
	}

	data, err := os.ReadFile(proxyConfigPath())
	if err != nil {
		return defaultUpstreamProxy()
	}

	var cfg struct {
		Proxy struct {
			Type string `json:"type"`
			Host string `json:"host"`
			Port int    `json:"port"`
		} `json:"proxy"`
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return defaultUpstreamProxy()
	}

	resolved := defaultUpstreamProxy()
	if host := strings.TrimSpace(cfg.Proxy.Host); host != "" {
		resolved.Host = host
	}
	if cfg.Proxy.Port >= 1 && cfg.Proxy.Port <= 65535 {
		resolved.Port = cfg.Proxy.Port
	}
	if typ := normalizeProxyType(cfg.Proxy.Type); typ != "" {
		resolved.Type = typ
	}
	return resolved
}

// normalizeProxyType maps config/env spellings onto the two transports the
// gateway actually implements: SOCKS5 and HTTP(S).
func normalizeProxyType(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "socks", "socks5", "socks5h":
		return "socks5"
	case "http":
		return "http"
	case "https":
		return "https"
	default:
		return ""
	}
}

// parseUpstreamProxy accepts "type://host:port" or a bare "host:port"
// (interpreted as SOCKS5).
func parseUpstreamProxy(raw string) (UpstreamProxy, bool) {
	raw = strings.TrimSpace(raw)
	if !strings.Contains(raw, "://") {
		raw = "socks5://" + raw
	}

	u, err := url.Parse(raw)
	if err != nil {
		return UpstreamProxy{}, false
	}
	proxyType := normalizeProxyType(u.Scheme)
	host := u.Hostname()
	port, portErr := strconv.Atoi(u.Port())
	if proxyType == "" || host == "" || portErr != nil || port < 1 || port > 65535 {
		return UpstreamProxy{}, false
	}
	return UpstreamProxy{Type: proxyType, Host: host, Port: port}, true
}

// IsModelRoutingEnabled checks proxy_config.json for mitm.model_routing_enabled.
func IsModelRoutingEnabled() bool {
	configPath := proxyConfigPath()

	data, err := os.ReadFile(configPath)
	if err != nil {
		log.Printf("[Config] Cannot read proxy_config at %s, defaulting to passthrough", configPath)
		return false
	}

	var cfg struct {
		Mitm struct {
			ModelRoutingEnabled *bool `json:"model_routing_enabled"`
		} `json:"mitm"`
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		// 解析失败必须按"未启用"处理：以前返回 true，会让网关在配置损坏时
		// 仍然宣称自己在做映射，排查时看到的是"映射开着但没有任何改写"。
		log.Printf("[Config] proxy_config parse failed at %s, defaulting to passthrough: %v", configPath, err)
		return false
	}

	if cfg.Mitm.ModelRoutingEnabled != nil {
		return *cfg.Mitm.ModelRoutingEnabled
	}
	return false
}

// LoadMitmHosts loads custom MITM host list from proxy_config.json (mitm.hosts field).
// Returns nil if not configured — caller should use defaults.
func LoadMitmHosts() []string {
	configPath := proxyConfigPath()

	data, err := os.ReadFile(configPath)
	if err != nil {
		return nil
	}

	var cfg struct {
		Mitm struct {
			Hosts []string `json:"hosts"`
		} `json:"mitm"`
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return nil
	}
	return cfg.Mitm.Hosts
}
