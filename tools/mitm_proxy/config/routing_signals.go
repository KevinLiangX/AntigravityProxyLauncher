package config

// 路由信号层。
//
// 与 LLMRouter 的关键字路由不同,这里的档位不是从"用户这句话在讲什么"猜出来的,
// 而是从请求里**可以直接读到的结构事实**推导出来的:
//
//   - 有没有图片 part            -> 硬事实,视觉模型是唯一选项
//   - 输入 token 是否超过窗口      -> 硬事实,小窗口模型根本装不下
//   - 客户端有没有显式指定档位      -> 硬事实,用户说了算
//
// 只有以上三条都沉默时,才退回短语匹配。而短语匹配识别的是**范围词**
// (所有/整个/everywhere),不是关键词主题 —— 用户表达"这活要扫全库"时
// 一定会用这些词,这是语言习惯而不是玄学。
//
// 语义分类(小模型/embedding)的实测结论:embedding+质心 33%、
// Qwen2.5-0.5B 零样本 42%,均低于本规则层的 67%。原因是"难度/范围"
// 在语义空间里几乎不可分,小模型容量也不足以判断任务规模。
// 因此本包不引入模型依赖。

import (
	"encoding/json"
	"regexp"
	"strings"
)

// RouteTier 是路由档位。刻意用能力/成本维度而非任务主题维度。
type RouteTier string

const (
	TierCheap  RouteTier = "cheap"  // 一次性小改动、单符号、语法问答
	TierMid    RouteTier = "mid"    // 常规改代码 / 排查单个报错
	TierStrong RouteTier = "strong" // 设计、跨模块重构、并发与性能
	TierLong   RouteTier = "long"   // 需要通读或批量处理大量文件
	TierVision RouteTier = "vision" // 带图像输入
)

// LongContextThreshold 是"这个请求已经装不进普通窗口"的判定线。
// 超过它就不再是偏好问题,而是硬约束。
const LongContextThreshold = 60_000

// RouteSignals 是从一次请求里可确定性读到的全部信息。
type RouteSignals struct {
	ExplicitTier   string // 客户端显式声明(模型名后缀 / X-Route-Tier),优先级最高
	HasImage       bool
	InputTokens    int
	HistoryTurns   int
	HasToolUse     bool
	LatestUserText string // 仅最新一条 user 消息,系统提示不参与
}

// RouteDecision 是分类结果,Reason 用于日志与调试 —— 每一次路由都必须能解释。
type RouteDecision struct {
	Tier   RouteTier
	Reason string
}

// 范围词:用户表达"这活要扫很多地方"时的必经词汇。命中即 long。
var scopePhrases = []string{
	"整个", "全部", "所有", "每个", "逐一", "逐个", "全库", "全项目",
	"整个项目", "整个仓库", "各处", "所有地方", "全局", "批量", "统一改",
	"whole repo", "entire repo", "every file", "everywhere", "all occurrences",
	"all files", "globally", "entire codebase", "whole codebase", "whole project",
	"across the repo", "across the codebase",
}

// scopeCountRe 捕获"数量词 + 文件类名词"这种范围表达,如"这三个文件""5个模块"。
// 比枚举所有数量词更稳,也不会把单个文件的改动误判成 long(需数量词与名词同时出现)。
var scopeCountRe = regexp.MustCompile(`(两|三|四|五|六|七|八|九|十|几|多|\d+)\s*(个)?\s*(文件|模块|服务|组件|目录|包|类|函数|接口|调用点)`)

// 设计/推理词:命中即 strong。
var designPhrases = []string{
	"架构", "方案", "设计", "重构", "规划", "死锁", "并发", "分布式", "性能优化",
	"瓶颈", "拆分", "分层", "一致性", "幂等", "分片", "选型", "权衡", "依赖循环",
	"architect", "redesign", "design a", "design the", "scalab", "sharding",
	"deadlock", "concurren", "trade-off", "tradeoff", "bottleneck", "restructure",
	"circular depend",
}

// 琐碎词:命中即 cheap。刻意保守 —— 误判成 cheap 的代价是好模型被降级,必须严进。
var trivialPhrases = []string{
	"格式化", "驼峰", "补注释", "加注释", "加个日志", "整理一下",
	"format ", "格式化", "rename ", "tidying", "sort the keys", "add a comment",
	"add a log line", "uppercase", "lowercase",
}

// 排障词:命中即 mid。
var debugPhrases = []string{
	"报错", "异常", "怎么修", "为什么", "崩溃", "排查", "不生效", "找不到",
	"error", "exception", "crash", "debug", "why does", "why is", "not working",
	"undefined", "null pointer", "stack trace", "failed",
}

// ClassifyRoute 按"硬信号优先、短语兜底"的顺序判定档位。
// 顺序本身是设计:越硬的信号越靠前,任何一步命中都不再往下猜。
func ClassifyRoute(sig RouteSignals) RouteDecision {
	if t := normalizeTier(sig.ExplicitTier); t != "" {
		return RouteDecision{Tier: t, Reason: "explicit"}
	}
	if sig.HasImage {
		return RouteDecision{Tier: TierVision, Reason: "image-part"}
	}
	if sig.InputTokens >= LongContextThreshold {
		return RouteDecision{Tier: TierLong, Reason: "context-overflow"}
	}

	text := strings.ToLower(sig.LatestUserText)
	if text != "" {
		if hit := firstHit(text, scopePhrases); hit != "" {
			return RouteDecision{Tier: TierLong, Reason: "scope:" + hit}
		}
		if hit := firstHit(text, designPhrases); hit != "" {
			return RouteDecision{Tier: TierStrong, Reason: "design:" + hit}
		}
		// 数量词只描述对象个数,判别力弱于设计意图,因此排在 design 之后:
		// "这两个服务的依赖循环" 是设计问题,不该被"两个服务"判成范围任务。
		if m := scopeCountRe.FindString(text); m != "" {
			return RouteDecision{Tier: TierLong, Reason: "scope-count:" + m}
		}
		if hit := firstHit(text, trivialPhrases); hit != "" {
			return RouteDecision{Tier: TierCheap, Reason: "trivial:" + hit}
		}
		if hit := firstHit(text, debugPhrases); hit != "" {
			return RouteDecision{Tier: TierMid, Reason: "debug:" + hit}
		}
	}

	// 无信号时默认 mid:宁可多花钱,不要为了省钱降级。
	return RouteDecision{Tier: TierMid, Reason: "default"}
}

func normalizeTier(s string) RouteTier {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "cheap":
		return TierCheap
	case "mid":
		return TierMid
	case "strong":
		return TierStrong
	case "long":
		return TierLong
	case "vision":
		return TierVision
	}
	return ""
}

func firstHit(text string, phrases []string) string {
	for _, p := range phrases {
		if strings.Contains(text, p) {
			return p
		}
	}
	return ""
}

// EstimateTokens 粗估 token 数:ASCII 约 4 字符/token,非 ASCII(中文等)约 1 字符/token。
// 只用来说明量级、驱动 LongContextThreshold 判定,不追求精确计数。
func EstimateTokens(s string) int {
	var ascii, nonASCII int
	for _, r := range s {
		if r < 128 {
			ascii++
		} else {
			nonASCII++
		}
	}
	return ascii/4 + nonASCII
}

// ExtractRouteSignals 从请求体里抽取路由信号。format 为 "anthropic" / "gemini" / "openai"。
// 与 ExtractLatestUserContent 的差别:这里额外读取结构与规模事实(图片、工具调用、
// 历史轮数、token 量级),这些才是真正决定"能不能跑"的信号。
func ExtractRouteSignals(body []byte, format string) RouteSignals {
	var sig RouteSignals
	sig.LatestUserText = ExtractLatestUserContent(body, format)

	switch format {
	case "gemini":
		var req struct {
			Contents []struct {
				Role  string `json:"role"`
				Parts []struct {
					Text       string          `json:"text"`
					InlineData json.RawMessage `json:"inlineData"`
					FileData   json.RawMessage `json:"fileData"`
				} `json:"parts"`
			} `json:"contents"`
			Tools json.RawMessage `json:"tools"`
			Total struct {
				Text string `json:"text"`
			} `json:"-"`
		}
		if err := json.Unmarshal(body, &req); err == nil {
			sig.HistoryTurns = len(req.Contents)
			for _, c := range req.Contents {
				for _, p := range c.Parts {
					if len(p.InlineData) > 0 || len(p.FileData) > 0 {
						sig.HasImage = true
					}
				}
			}
			if len(req.Tools) > 0 && string(req.Tools) != "null" && string(req.Tools) != "[]" {
				sig.HasToolUse = true
			}
		}
	default: // anthropic 与 openai 共享 messages 骨架
		var req struct {
			Messages []struct {
				Role    string          `json:"role"`
				Content json.RawMessage `json:"content"`
			} `json:"messages"`
			Tools json.RawMessage `json:"tools"`
		}
		if err := json.Unmarshal(body, &req); err == nil {
			sig.HistoryTurns = len(req.Messages)
			for _, m := range req.Messages {
				raw := strings.ToLower(string(m.Content))
				if strings.Contains(raw, `"type":"image"`) ||
					strings.Contains(raw, `"type": "image"`) ||
					strings.Contains(raw, `"type":"image_url"`) ||
					strings.Contains(raw, `"type": "image_url"`) {
					sig.HasImage = true
				}
				if strings.Contains(raw, `"type":"tool_use"`) ||
					strings.Contains(raw, `"type": "tool_use"`) ||
					strings.Contains(raw, `"type":"tool_result"`) ||
					strings.Contains(raw, `"type": "tool_result"`) {
					sig.HasToolUse = true
				}
			}
			if len(req.Tools) > 0 && string(req.Tools) != "null" && string(req.Tools) != "[]" {
				sig.HasToolUse = true
			}
		}
	}

	// token 量级按整个请求体估,而不是只看最新一条消息 ——
	// 上下文是累积的,窗口压力来自总量。
	sig.InputTokens = EstimateTokens(string(body))
	return sig
}

// ParseExplicitTier 从模型名后缀或 header 解析客户端显式指定的档位。
// 支持 "claude-sonnet-5-5@strong" 形式,以及 X-Route-Tier: strong。
// 返回清理后的模型名与档位(未指定时档位为空串)。
func ParseExplicitTier(model string, headers map[string]string) (cleanModel string, tier string) {
	cleanModel = model
	if v, ok := headers["X-Route-Tier"]; ok {
		tier = strings.TrimSpace(v)
	}
	if i := strings.LastIndex(model, "@"); i > 0 && i < len(model)-1 {
		if t := normalizeTier(model[i+1:]); t != "" {
			return model[:i], string(t)
		}
	}
	return cleanModel, tier
}
