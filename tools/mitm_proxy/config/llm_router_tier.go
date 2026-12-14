package config

import (
	"encoding/json"
	"strings"
)

// FindLLMRouterTierMatch 按档位选取规则。
//
// 与 FindLLMRouterMatch 的区别：关键词路由读的是"用户在说什么"，档位路由读的是
// "这个请求客观上需要什么"（有没有图片、上下文多大、客户端有没有指定档位）。
// 后者更硬，所以在 ResolveLLMRouterTarget 里先于关键词生效。
//
// 只返回第一条启用的、tier 完全一致的规则；没有就返回 nil，让调用方回退到
// 关键词路由 —— 配置里没写 tier 的用户行为完全不变。
func (c *RoutingConfig) FindLLMRouterTierMatch(tier string) *LLMRouterRule {
	if c.LLMRouter == nil {
		return nil
	}
	want := strings.ToLower(strings.TrimSpace(tier))
	if want == "" {
		return nil
	}
	for i := range c.LLMRouter.Rules {
		rule := &c.LLMRouter.Rules[i]
		if !rule.Enabled {
			continue
		}
		if strings.ToLower(strings.TrimSpace(rule.Tier)) != want {
			continue
		}
		// 只有 tier 没有目标的规则等于误配置，跳过比返回空目标更安全。
		if rule.TargetModel == "" && rule.TargetProviderID == "" {
			continue
		}
		return rule
	}
	return nil
}

// extractModelName 读请求体里的模型名。三种格式（anthropic / gemini / openai）
// 都用顶层 "model" 字段，因此不需要按 format 分支。
func extractModelName(body []byte) string {
	var req struct {
		Model string `json:"model"`
	}
	if err := json.Unmarshal(body, &req); err != nil {
		return ""
	}
	return req.Model
}
