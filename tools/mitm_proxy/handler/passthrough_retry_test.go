package handler

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/elazarl/goproxy"
)

// timeoutErr mimics a dead egress path: the dial/handshake never completes.
type timeoutErr struct{}

func (timeoutErr) Error() string   { return "i/o timeout" }
func (timeoutErr) Timeout() bool   { return true }
func (timeoutErr) Temporary() bool { return true }

func TestIsRetryablePassthroughError(t *testing.T) {
	testCases := []struct {
		name     string
		err      error
		expected bool
	}{
		{"nil", nil, false},
		{"eof", io.EOF, true},
		{"unexpected eof", io.ErrUnexpectedEOF, true},
		{"connection reset", errors.New("read tcp: connection reset by peer"), true},
		{"timeout", timeoutErr{}, false},
		{"wrapped timeout", fmt.Errorf("roundtrip failed: %w", timeoutErr{}), false},
		{"context canceled", context.Canceled, false},
		{"context deadline", context.DeadlineExceeded, false},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {
			if got := isRetryablePassthroughError(tc.err); got != tc.expected {
				t.Errorf("isRetryablePassthroughError(%v) = %v, want %v", tc.err, got, tc.expected)
			}
		})
	}
}

// A blackholed node must fail fast on model calls: retrying a timeout only
// stacks more waiting on top of the client's.
func TestRoundTripWithRetry_DoesNotRetryTimeout(t *testing.T) {
	req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse", strings.NewReader(`{}`))

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		return nil, timeoutErr{}
	})}

	resp, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries)
	if resp != nil {
		t.Fatalf("expected nil response on dead path, got %+v", resp)
	}
	if err == nil {
		t.Fatal("expected an error on dead path, got nil")
	}
	if calls != 1 {
		t.Fatalf("timeout should not be retried: upstream attempts = %d, want 1", calls)
	}
}

// Idempotent control RPCs are the exception: one swallowed TLS ClientHello makes
// the IDE mark every Gemini model unavailable, so a timeout gets one more try.
func TestRoundTripWithRetry_RetriesTimeoutOnControlRPC(t *testing.T) {
	req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist", strings.NewReader(`{}`))

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		return nil, timeoutErr{}
	})}

	resp, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries)
	if resp != nil || err == nil {
		t.Fatalf("expected (nil, err), got (%+v, %v)", resp, err)
	}
	if calls < 2 {
		t.Fatalf("control RPC timeout should be retried: upstream attempts = %d, want >= 2", calls)
	}
}

// Canceled requests are never retried, even for control RPCs.
func TestRoundTripWithRetry_DoesNotRetryCanceledControlRPC(t *testing.T) {
	req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:listExperiments", strings.NewReader(`{}`))

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		return nil, context.Canceled
	})}

	if _, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries); err == nil {
		t.Fatal("expected an error")
	}
	if calls != 1 {
		t.Fatalf("canceled request must not be retried: upstream attempts = %d, want 1", calls)
	}
}

// headerTimeoutErr 复刻 Go 1.27 net/http 的 errTimeout（timeoutError）：
// 它实现 Is(context.DeadlineExceeded)，因此 errors.Is(err, context.DeadlineExceeded)
// 对它返回 true。这正是"控制类 RPC 一次都不重试"的隐形陷阱。
type headerTimeoutErr struct{}

func (headerTimeoutErr) Error() string     { return "net/http: timeout awaiting response headers" }
func (headerTimeoutErr) Timeout() bool     { return true }
func (headerTimeoutErr) Temporary() bool   { return true }
func (headerTimeoutErr) Is(err error) bool { return err == context.DeadlineExceeded }

// 先钉住这个陷阱本身：如果哪天 Go 改了语义，这个测试会先失败，而不是线上悄悄不成灾。
func TestHeaderTimeoutError_IsAlsoDeadlineExceeded(t *testing.T) {
	err := headerTimeoutErr{}
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("前提已变：header timeout 不再等价于 DeadlineExceeded，可以重新审视重试判定")
	}
	if !isHeaderTimeoutError(err) {
		t.Fatalf("isHeaderTimeoutError 应识别被包装过的头部超时")
	}
	if !isHeaderTimeoutError(fmt.Errorf("roundtrip failed: %w", err)) {
		t.Fatalf("isHeaderTimeoutError 应穿透 fmt.Errorf 包装")
	}
}

// 控制类 RPC（listExperiments / loadCodeAssist / ...）遇到头部超时必须换连接重试：
// 它们的失败会让 IDE 认为"所有 Gemini 模型都不可用"。
func TestRoundTripWithRetry_ControlRPC_RetriesHeaderTimeout(t *testing.T) {
	req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:listExperiments", strings.NewReader(`{}`))

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		if calls == 1 {
			return nil, headerTimeoutErr{}
		}
		return &http.Response{
			StatusCode: 200,
			Header:     make(http.Header),
			Body:       io.NopCloser(strings.NewReader(`{"experiments":[]}`)),
		}, nil
	})}

	resp, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries)
	if err != nil {
		t.Fatalf("期望重试后成功，实际 err=%v", err)
	}
	if resp == nil || resp.StatusCode != 200 {
		t.Fatalf("期望 200，实际 %+v", resp)
	}
	if calls != 2 {
		t.Fatalf("期望 2 次尝试，实际 %d", calls)
	}
}

// 模型调用（流式）保持 fail-fast：头部超时不重试，避免在客户端已等待的延迟上再叠一层。
func TestRoundTripWithRetry_StreamCall_DoesNotRetryHeaderTimeout(t *testing.T) {
	req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse", strings.NewReader(`{}`))

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		return nil, headerTimeoutErr{}
	})}

	resp, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries)
	if err == nil || resp != nil {
		t.Fatalf("流式调用应直接失败，实际 resp=%v err=%v", resp, err)
	}
	if calls != 1 {
		t.Fatalf("流式调用不应重试，实际尝试 %d 次", calls)
	}
}

// 客户端已经走了（context 被取消）就不要再重试：重试只会打在一个没人要的请求上。
func TestRoundTripWithRetry_ControlRPC_ClientGoneDoesNotRetry(t *testing.T) {
	base := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist", strings.NewReader(`{}`))
	reqCtx, cancel := context.WithCancel(base.Context())
	cancel()
	req := base.WithContext(reqCtx)

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		return nil, headerTimeoutErr{}
	})}

	if _, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries); err == nil {
		t.Fatalf("客户端已取消时应返回错误")
	}
	if calls != 1 {
		t.Fatalf("客户端已取消时不应重试，实际尝试 %d 次", calls)
	}
}

// canceledBody 复刻「头部已到、读体时客户端已断开」：Chromium 侧那个 3s 预算
// 用完之后 connection 就没了，ReadAll 返回 context.Canceled。
type canceledBody struct{ err error }

func (b canceledBody) Read([]byte) (int, error) { return 0, b.err }
func (b canceledBody) Close() error             { return nil }

// 这是一条回归测试：截断分支曾经无条件 continue，把 isRetryablePassthroughError
// 的判据整个绕过去，于是客户端早就走了、网关还在替它重试两轮，最后补一条 502。
// 实测一次会话攒出 100 条 /v1internal:listExperiments → 502。
func TestRoundTripWithRetry_DoesNotRetryBodyReadCancel(t *testing.T) {
	// 只测非流式：流式请求在头部到达时就已转发，不会走到读体这条路径。
	for _, path := range []string{"/v1internal:listExperiments"} {
		t.Run(path, func(t *testing.T) {
			req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com"+path, strings.NewReader(`{}`))

			calls := 0
			ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
				calls++
				return &http.Response{
					StatusCode: 200,
					Header:     http.Header{"Content-Type": []string{"application/json"}},
					Body:       canceledBody{err: context.Canceled},
					Request:    r,
				}, nil
			})}

			resp, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries)
			if calls != 1 {
				t.Fatalf("body read canceled by client must not be retried: attempts = %d, want 1", calls)
			}
			if err == nil {
				t.Fatal("expected an error to propagate")
			}
			if !errors.Is(err, context.Canceled) {
				t.Fatalf("error must keep wrapping context.Canceled for the caller to classify, got %v", err)
			}
			if resp != nil {
				t.Fatalf("no response should be forwarded when the read was truncated, got %+v", resp)
			}
		})
	}
}

// 5xx 且客户端已断开时同样不该继续重试。
func TestRoundTripWithRetry_DoesNotRetry5xxWhenClientGone(t *testing.T) {
	req := httptest.NewRequest("POST", "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist", strings.NewReader(`{}`))
	reqCtx, cancel := context.WithCancel(req.Context())
	cancel() // 客户端已经走了
	req = req.WithContext(reqCtx)

	calls := 0
	ctx := &goproxy.ProxyCtx{RoundTripper: goproxy.RoundTripperFunc(func(r *http.Request, c *goproxy.ProxyCtx) (*http.Response, error) {
		calls++
		return &http.Response{
			StatusCode: 503,
			Header:     http.Header{},
			Body:       io.NopCloser(strings.NewReader("")),
			Request:    r,
		}, nil
	})}

	if _, err := roundTripWithRetry("Test", req, []byte(`{}`), ctx, passthroughMaxRetries); err == nil {
		t.Fatal("expected an error")
	}
	if calls > 1 {
		t.Fatalf("canceled client must not be retried: attempts = %d, want <= 1", calls)
	}
}
