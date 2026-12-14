package config

import (
	"strings"
	"testing"
)

// 档位路由的契约：
//   1. 结构事实优先于关键词——图片/超窗/显式档位/范围词决定后不再猜；
//   2. 配置里没有 tier 规则时，行为与 2.8.x 完全一致（纯关键词路由）；
//   3. 只命中启用的、tier 完全一致的规则。

func routerConfig(rules ...LLMRouterRule) *RoutingConfig {
	return &RoutingConfig{
		LLMRouter: &LLMRouterConfig{
			Enabled:           true,
			DefaultProviderID: "default-provider",
			DefaultModel:      "default-model",
			Rules:             rules,
		},
	}
}

func routerTrigger() *RoutingRule {
	return &RoutingRule{
		SourceModelPattern: "claude-sonnet-5-5",
		TargetProviderID:   LLMRouterSpecialID,
		Enabled:            true,
	}
}

func anthropicBody(model, text string) []byte {
	return []byte(`{"model":"` + model + `","messages":[{"role":"user","content":"` + text + `"}]}`)
}

func TestTierMatchByScopePhrase(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "long", TargetProviderID: "long-provider", TargetModel: "long-model", Enabled: true},
		LLMRouterRule{Keywords: []string{"重构"}, TargetProviderID: "kw-provider", TargetModel: "kw-model", Enabled: true},
	)

	provider, model := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "把整个仓库的日志统一改一遍"), "anthropic")

	if provider != "long-provider" || model != "long-model" {
		t.Fatalf("范围词应命中 long 档位，实际 %s/%s", provider, model)
	}
}

func TestTierMatchByImage(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "vision", TargetProviderID: "vision-provider", TargetModel: "vision-model", Enabled: true},
	)
	body := []byte(`{"model":"claude-sonnet-5-5","messages":[{"role":"user","content":[{"type":"image","source":{"data":"..."}},{"type":"text","text":"这是什么"}]}]}`)

	provider, _ := rc.ResolveLLMRouterTarget(routerTrigger(), body, "anthropic")

	if provider != "vision-provider" {
		t.Fatalf("带图片应命中 vision 档位，实际 %s", provider)
	}
}

func TestExplicitTierBeatsEverything(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "cheap", TargetProviderID: "cheap-provider", TargetModel: "cheap-model", Enabled: true},
		LLMRouterRule{Tier: "strong", TargetProviderID: "strong-provider", TargetModel: "strong-model", Enabled: true},
	)

	// 文本本身是琐碎任务，但模型名后缀显式要求 strong。
	provider, _ := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5@strong", "帮我格式化一下"), "anthropic")

	if provider != "strong-provider" {
		t.Fatalf("显式档位应优先，实际 %s", provider)
	}
}

func TestTierFallsBackToKeywordWhenNoTierRule(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Keywords: []string{"重构"}, TargetProviderID: "kw-provider", TargetModel: "kw-model", Enabled: true},
	)

	provider, model := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "帮我重构这个模块"), "anthropic")

	if provider != "kw-provider" || model != "kw-model" {
		t.Fatalf("没有 tier 规则时应回退关键词路由，实际 %s/%s", provider, model)
	}
}

func TestTierFallsBackToDefaultWhenNothingMatches(t *testing.T) {
	rc := routerConfig()

	provider, model := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "随便聊聊"), "anthropic")

	if provider != "default-provider" || model != "default-model" {
		t.Fatalf("无匹配应回退 default，实际 %s/%s", provider, model)
	}
}

func TestDisabledTierRuleIgnored(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "long", TargetProviderID: "long-provider", TargetModel: "long-model", Enabled: false},
	)

	provider, _ := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "把整个项目都改一遍"), "anthropic")

	if provider == "long-provider" {
		t.Fatal("未启用的 tier 规则不应命中")
	}
}

func TestTierRuleWithoutTargetIsSkipped(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "long", Enabled: true},
	)

	provider, _ := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "整个仓库都改"), "anthropic")

	if provider == "" {
		t.Fatal("目标为空的 tier 规则应被跳过，回退到 default")
	}
}

func TestTierMatchIsCaseInsensitive(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "STRONG", TargetProviderID: "strong-provider", TargetModel: "strong-model", Enabled: true},
	)

	provider, _ := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "这个架构设计怎么权衡"), "anthropic")

	if provider != "strong-provider" {
		t.Fatalf("tier 匹配应忽略大小写，实际 %s", provider)
	}
}

func TestTierRuleForGeminiBuiltinSkippedOnAnthropic(t *testing.T) {
	rc := routerConfig(
		LLMRouterRule{Tier: "strong", TargetProviderID: GeminiBuiltinProviderID, TargetModel: "gemini-pro", Enabled: true},
	)

	provider, model := rc.ResolveLLMRouterTarget(routerTrigger(), anthropicBody("claude-sonnet-5-5", "重构并发模型"), "anthropic")

	if provider == GeminiBuiltinProviderID {
		t.Fatal("gemini builtin 目标不应用于 anthropic 格式请求")
	}
	if provider != "default-provider" || !strings.Contains(model, "default") {
		t.Fatalf("应回退 default，实际 %s/%s", provider, model)
	}
}
