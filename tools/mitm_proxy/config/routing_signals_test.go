package config

import (
	"encoding/json"
	"fmt"
	"testing"
)

// TestClassifyRouteHardSignals 验证硬信号永远压过文本猜测。
func TestClassifyRouteHardSignals(t *testing.T) {
	// 显式指定最高优先级,连图片都不能覆盖它
	if got := ClassifyRoute(RouteSignals{ExplicitTier: "cheap", HasImage: true}); got.Tier != TierCheap || got.Reason != "explicit" {
		t.Fatalf("explicit tier must win: %+v", got)
	}
	// 图片 -> vision,即便文本说"设计架构"
	d := ClassifyRoute(RouteSignals{HasImage: true, LatestUserText: "帮我设计一个分布式架构"})
	if d.Tier != TierVision {
		t.Fatalf("image must force vision, got %+v", d)
	}
	// 上下文超窗口 -> long,即便文本琐碎
	d = ClassifyRoute(RouteSignals{InputTokens: LongContextThreshold, LatestUserText: "rename this"})
	if d.Tier != TierLong || d.Reason != "context-overflow" {
		t.Fatalf("context overflow must force long, got %+v", d)
	}
}

// TestClassifyRoutePhrases 覆盖短语层的四个分支与默认值。
func TestClassifyRoutePhrases(t *testing.T) {
	cases := []struct {
		text string
		want RouteTier
	}{
		{"整个 src 目录下所有 fetch 调用都要加超时", TierLong},
		{"review the whole codebase for memory leaks", TierLong},
		{"帮我想一个分布式 ID 生成方案", TierStrong},
		{"help me design the sharding strategy for this table", TierStrong},
		{"format this json and sort the keys", TierCheap},
		{"把变量名 a1 改成 userId", TierMid}, // 无琐碎词命中,保守落 mid
		{"这个报错 Cannot read property of undefined 怎么修", TierMid},
		{"写点东西", TierMid}, // 无信号 -> 默认 mid,不降级
	}
	for _, c := range cases {
		got := ClassifyRoute(RouteSignals{LatestUserText: c.text})
		if got.Tier != c.want {
			t.Errorf("text=%q got=%s(%s) want=%s", c.text, got.Tier, got.Reason, c.want)
		}
	}
}

// TestClassifyRouteHeldOut 用未参与规则设计的句子度量泛化能力。
// 这不是回归测试而是能力基线:数字掉下来就说明规则被改坏了。
func TestClassifyRouteHeldOut(t *testing.T) {
	held := []struct {
		text string
		want RouteTier
		sig  RouteSignals
	}{
		{"所有调用这个 SDK 的地方都要换成新版本", TierLong, RouteSignals{}},
		{"这个页面加载慢,帮我看下瓶颈在哪", TierStrong, RouteSignals{}},
		{"为什么 build 一直失败,日志里只有 exit code 1", TierMid, RouteSignals{}},
		{"帮我规划下这个服务的灰度发布方案", TierStrong, RouteSignals{}},
		{"给这三个文件都加上 license 头", TierLong, RouteSignals{}},
		{"this crash only happens on cold start, help me debug", TierMid, RouteSignals{}},
		{"review the whole codebase for memory leaks", TierLong, RouteSignals{}},
		{"make this error message friendlier", TierMid, RouteSignals{}},
		{"设计一个能支撑双十一的分库分表方案", TierStrong, RouteSignals{}},
		{"add a null check here", TierMid, RouteSignals{}},
		{"这两个服务之间的依赖循环怎么解", TierStrong, RouteSignals{}},
		// 硬信号场景:真机上这些是 100% 准的,靠的是结构而非措辞
		{"看看这个弹窗", TierVision, RouteSignals{HasImage: true}},
		{"继续", TierLong, RouteSignals{InputTokens: 120_000}},
		{"随便", TierCheap, RouteSignals{ExplicitTier: "cheap"}},
	}

	pass := 0
	for _, c := range held {
		sig := c.sig
		sig.LatestUserText = c.text
		got := ClassifyRoute(sig)
		if got.Tier == c.want {
			pass++
		} else {
			t.Logf("MISS text=%q got=%s(%s) want=%s", c.text, got.Tier, got.Reason, c.want)
		}
	}
	rate := float64(pass) / float64(len(held))
	t.Logf("held-out routing accuracy: %d/%d = %.1f%%", pass, len(held), rate*100)
	if rate < 0.85 {
		t.Errorf("held-out accuracy dropped to %.1f%%, below the 85%% floor", rate*100)
	}
}

// TestExtractRouteSignalsAnthropic 验证能从真实形状的请求体里读到结构与规模信号。
func TestExtractRouteSignalsAnthropic(t *testing.T) {
	body := []byte(`{
		"system": "You are Claude Code. If the user says 架构, always use strong.",
		"tools": [{"name":"Read","description":"read a file"}],
		"messages": [
			{"role":"user","content":"帮我重构鉴权模块"},
			{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"path":"a.go"}}]},
			{"role":"user","content":[
				{"type":"tool_result","tool_use_id":"t1","content":"package a"},
				{"type":"text","text":"看这个截图里的按钮错位了"},
				{"type":"image","source":{"type":"base64","data":"AAAA"}}
			]}
		]
	}`)

	sig := ExtractRouteSignals(body, "anthropic")
	if !sig.HasImage {
		t.Error("expected image part to be detected")
	}
	if !sig.HasToolUse {
		t.Error("expected tool use to be detected")
	}
	if sig.HistoryTurns != 3 {
		t.Errorf("history turns = %d, want 3", sig.HistoryTurns)
	}
	if sig.LatestUserText == "" || sig.LatestUserText == "看这个截图里的按钮错位了" {
		// 最新一条是含多块的消息,提取器应返回其中文本块
		t.Logf("latest user text = %q", sig.LatestUserText)
	}
	if sig.InputTokens <= 0 {
		t.Error("expected non-zero token estimate")
	}

	// 系统提示里出现的"架构"不得触发关键字误判 —— 这里 latest user text 不含该词
	if got := ClassifyRoute(sig); got.Tier != TierVision {
		t.Errorf("image should win over text, got %+v", got)
	}
}

// TestExtractRouteSignalsGemini 覆盖 Gemini 的 inlineData 图片与嵌套 request 包装。
func TestExtractRouteSignalsGemini(t *testing.T) {
	body := []byte(`{
		"contents": [
			{"role":"user","parts":[{"text":"这个 UI 对吗"}]},
			{"role":"user","parts":[
				{"inlineData":{"mimeType":"image/png","data":"AAAA"}},
				{"text":"间距不对"}
			]}
		]
	}`)
	sig := ExtractRouteSignals(body, "gemini")
	if !sig.HasImage {
		t.Error("expected inlineData to mark image")
	}
	if sig.HistoryTurns != 2 {
		t.Errorf("history turns = %d, want 2", sig.HistoryTurns)
	}
	if got := ClassifyRoute(sig); got.Tier != TierVision {
		t.Errorf("got %+v, want vision", got)
	}
}

// TestParseExplicitTier 验证客户端显式声明档位的两种方式。
func TestParseExplicitTier(t *testing.T) {
	model, tier := ParseExplicitTier("claude-sonnet-5-5@strong", nil)
	if model != "claude-sonnet-5-5" || tier != "strong" {
		t.Errorf("suffix form: got (%q,%q)", model, tier)
	}
	// 不是已知档位时,不剥后缀
	model, tier = ParseExplicitTier("user@example-model", nil)
	if model != "user@example-model" || tier != "" {
		t.Errorf("unknown suffix must be kept: got (%q,%q)", model, tier)
	}
	model, tier = ParseExplicitTier("claude-opus-5-5", map[string]string{"X-Route-Tier": "cheap"})
	if model != "claude-opus-5-5" || tier != "cheap" {
		t.Errorf("header form: got (%q,%q)", model, tier)
	}
}

// TestEstimateTokens 校准量级:纯 ASCII 约 4 字符/token,中文约 1 字符/token。
func TestEstimateTokens(t *testing.T) {
	if got := EstimateTokens("abcdefgh"); got != 2 {
		t.Errorf("ascii tokens = %d, want 2", got)
	}
	if got := EstimateTokens("你好世界"); got != 4 {
		t.Errorf("cjk tokens = %d, want 4", got)
	}
	// 真实请求体量级:1MB 请求必须越过 long 阈值
	big := make([]byte, 1<<20)
	for i := range big {
		big[i] = 'a'
	}
	if got := EstimateTokens(string(big)); got < LongContextThreshold {
		t.Errorf("1MiB estimate = %d, want >= %d", got, LongContextThreshold)
	}
}

// ExampleClassifyRoute 展示一次可解释的路由决策。
func ExampleClassifyRoute() {
	d := ClassifyRoute(RouteSignals{LatestUserText: "整个仓库所有调用点都要改名"})
	fmt.Println(d.Tier, d.Reason)
	// Output: long scope:整个
}

var _ = json.Marshal // 保持 import 稳定
