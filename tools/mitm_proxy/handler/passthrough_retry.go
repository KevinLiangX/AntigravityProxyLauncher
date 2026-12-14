package handler

import (
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/elazarl/goproxy"
)

// passthroughMaxRetries bounds how many extra attempts a passthrough request
// gets when the upstream fails transiently (transport errors such as EOF or
// connection reset, HTTP 5xx, truncated response body) — 3 attempts total.
const passthroughMaxRetries = 2

// passthroughRetryBaseDelay is multiplied by the retry number (1s, 2s, ...)
// for backoff, matching the OpenAI provider retry policy.
const passthroughRetryBaseDelay = time.Second

// passthroughRetryBudget is the wall-clock ceiling for one request across all
// attempts, backoff included. A dead egress path (blackholed node: SOCKS5
// handshake succeeds, TLS ClientHello is swallowed) used to burn one full
// transport timeout per attempt, tripling the wait before the client saw a 502.
const passthroughRetryBudget = 20 * time.Second

// slowHeaderWarn is how long the wait for upstream response headers may take
// before it is logged. Gemini flushes headers only when the first chunk is
// ready, so this is the prefill latency of the request: a few seconds is
// normal on a large replayed history, tens of seconds means a weak egress path.
const slowHeaderWarn = 3 * time.Second

// passthroughControlRetryBudget is the ceiling for idempotent control RPCs
// (listExperiments / loadCodeAssist / fetchUserInfo / ...). They are cheap and
// their failure is amplified: one swallowed TLS ClientHello makes the IDE treat
// all Gemini models as unavailable. Each attempt is capped separately by
// controlAttemptTimeout, so three attempts (10s + 1s + 10s + 2s + 10s) fit in
// this budget and a transient node hiccup no longer surfaces as a 502 that
// breaks model selection.
const passthroughControlRetryBudget = 32 * time.Second

// controlAttemptTimeout caps a single attempt of an idempotent control RPC
// (listExperiments / loadCodeAssist / fetchAvailableModels / fetchUserInfo).
//
// 这些 RPC 是几百字节的 JSON，实测 1-2s 就有响应；而 transport 的头部等待上限
// （120-180s）是照 600KB prefill 定的。用同一个上限去等一个本该 1s 回来的
// 控制请求，等于把整份重试预算烧在第一次尝试上——预算只有 32s，第一次就等
// 120s，后面的重试永远不会发生。
const controlAttemptTimeout = 10 * time.Second

// isHeaderTimeoutError 识别 net/http 的响应头等待超时。
//
// 必须在 errors.Is(err, context.DeadlineExceeded) 之前判断：Go 1.27 里
// 这个错误的类型是带
//
//	func (e *timeoutError) Is(err error) bool { return err == context.DeadlineExceeded }
//
// 的 timeoutError，所以 errors.Is(err, context.DeadlineExceeded) 对它返回 true。
// 于是 isRetryableControlRPCTimeout 会把「上游迟迟不回头部」当成「客户端自己
// 放弃了」，直接判成一次都不许重试——线上那 259 条
// "not retrying after ... timeout awaiting response headers" 紧跟 502 就是这么来的：
// 重试逻辑写了、预算也留了，但一次都没执行过。
func isHeaderTimeoutError(err error) bool {
	if err == nil {
		return false
	}
	return strings.Contains(err.Error(), "timeout awaiting response headers")
}

// isTimeoutOrCanceled reports whether err is a timeout, a cancellation, or a
// caller deadline — the class that is only worth retrying for idempotent
// control RPCs.
func isTimeoutOrCanceled(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) ||
		errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}

// isRetryableControlRPCTimeout narrows isTimeoutOrCanceled to genuine transport
// timeouts. The caller's own cancellation (context.Canceled) and its deadline
// (context.DeadlineExceeded) stay one-shot even for control RPCs: the client is
// already gone, so retrying would only waste a request.
func isRetryableControlRPCTimeout(err error) bool {
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	return isTimeoutOrCanceled(err)
}

// isRetryablePassthroughError reports whether another attempt can plausibly
// succeed. Timeouts and client cancellations are one-shot for model calls: the
// path or the caller is gone, and retrying only multiplies the latency the user
// sees.
func isRetryablePassthroughError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) ||
		errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, os.ErrDeadlineExceeded) {
		return false
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return false
	}
	return true
}

// readRequestBody consumes and returns the client request body, capped at
// maxRequestBodySize, so every upstream attempt can replay it. Returns nil
// when the request carries no body.
func readRequestBody(r *http.Request) ([]byte, error) {
	return readRequestBodyCapped(r)
}

// roundTripWithRetry sends r upstream through the proxy chain (ctx.RoundTrip,
// which includes the configured SOCKS5 transport) and retries transient
// failures. bodyBytes is the buffered request body replayed on every attempt
// (nil = no body); maxRetries bounds the number of extra attempts.
//
// Retrying is safe because nothing has been forwarded to the client when these
// failures happen: transport errors and HTTP 5xx precede any client-visible
// data, and a truncated response body is detected before the client receives
// it. Streaming responses (SSE / streamGenerateContent) are forwarded as soon
// as the headers arrive and are never buffered or retried after that.
//
// Returns the upstream response — buffered for non-stream requests (with gzip
// bodies decompressed and Content-Encoding dropped), live and unbuffered for
// streams — or (nil, lastErr) once the attempts are exhausted.
func roundTripWithRetry(tag string, r *http.Request, bodyBytes []byte, ctx *goproxy.ProxyCtx, maxRetries int) (*http.Response, error) {
	isStream := strings.Contains(r.URL.Path, "streamGenerateContent")
	// Idempotent control RPCs get one extra attempt even on timeout: their
	// failure cascades into "all Gemini models unavailable" in the IDE, and a
	// node hiccup is usually gone a second later. Model calls keep the strict
	// fail-fast policy so a dead path cannot stack latency.
	controlRPC := isNonModelRpc(r.URL.Path)
	budget := passthroughRetryBudget
	if controlRPC {
		budget = passthroughControlRetryBudget
	}

	start := time.Now()
	var lastErr error
	clientCtx := r.Context() // 整个重试过程共用：判断"客户端是否还在等"
	for attempt := 0; attempt <= maxRetries; attempt++ {
		// 客户端已经放弃：再发一次只是白烧一次上游配额，还会把日志刷成一串 502。
		// 首次尝试仍照发（请求刚到时取消与否存在竞态），重试则一律不再发。
		if attempt > 0 && clientCtx.Err() != nil {
			lastErr = fmt.Errorf("client canceled before attempt %d: %w", attempt+1, clientCtx.Err())
			break
		}
		if attempt > 0 {
			delay := passthroughRetryBaseDelay * time.Duration(attempt)
			if spent := time.Since(start); spent+delay >= budget {
				log.Printf("[%s] Passthrough %s: abandoning retries after %d attempt(s) (%v of %v budget used, last: %v)",
					tag, r.URL.Path, attempt, spent.Round(time.Millisecond), budget, lastErr)
				break
			}
			log.Printf("[%s] Passthrough %s: transient upstream failure, retry %d/%d in %v (elapsed %v, last: %v)",
				tag, r.URL.Path, attempt, maxRetries, delay,
				time.Since(start).Round(time.Millisecond), lastErr)
			time.Sleep(delay)
		}

		// Rebuild the body for each attempt (the transport consumes it).
		if bodyBytes != nil {
			r.Body = io.NopCloser(bytes.NewBuffer(bodyBytes))
			r.ContentLength = int64(len(bodyBytes))
		} else {
			r.Body = http.NoBody
			r.ContentLength = 0
		}

		// 控制类 RPC 单独设短超时（见 controlAttemptTimeout），并记录客户端自己的
		// context：它才是"人已经走了"的判据，而不是错误类型。
		// 只给非流式的控制类 RPC 设单次超时：流式响应在头部到达后要一直读到结束，
		// 给它挂 10s deadline 等于在第 10 秒自己掐断自己的流。
		attemptCtx, cancelAttempt := clientCtx, context.CancelFunc(func() {})
		if controlRPC && !isStream {
			attemptCtx, cancelAttempt = context.WithTimeout(clientCtx, controlAttemptTimeout)
			r = r.WithContext(attemptCtx)
		}

		attemptStart := time.Now()
		resp, err := ctx.RoundTrip(r)
		cancelAttempt()

		if err != nil {
			lastErr = fmt.Errorf("roundtrip failed: %w", err)
			retryable := isRetryablePassthroughError(err) || (controlRPC && isRetryableControlRPCTimeout(err))
			// 头部等待超时、或本次尝试自己的短超时到期：只要客户端还在等，就换一条
			// 新连接再试。这两类失败都发生在任何字节写给客户端之前，重试是安全的。
			if controlRPC && clientCtx.Err() == nil &&
				(isHeaderTimeoutError(err) || attemptCtx.Err() == context.DeadlineExceeded) {
				retryable = true
				log.Printf("[%s] Passthrough %s: control RPC timed out after %v (client still waiting, attempt %d/%d)",
					tag, r.URL.Path, time.Since(attemptStart).Round(time.Millisecond), attempt+1, maxRetries+1)
			}
			if !retryable {
				// Timeout or cancellation on a model call: another attempt cannot
				// help and would only stack more waiting on top of the client's.
				log.Printf("[%s] Passthrough %s: not retrying after %v (dead path or canceled request)",
					tag, r.URL.Path, lastErr)
				break
			}
			// 那条卡死的连接可能还躺在池子里：不抽走，下一次尝试大概率撞上同一片乌云。
			if ctx.Proxy != nil && ctx.Proxy.Tr != nil {
				ctx.Proxy.Tr.CloseIdleConnections()
			}
			continue
		}
		if resp == nil || resp.Body == nil {
			lastErr = fmt.Errorf("upstream returned empty response")
			continue
		}

		// Headers received: the stream is live, forward immediately — never
		// buffer, never retry after this point. The wait for those headers is
		// the request's prefill latency, which is worth a line on a weak path.
		headerWait := time.Since(attemptStart)
		if headerWait >= slowHeaderWarn {
			log.Printf("[%s] upstream headers %s: status=%d attempt=%d/%d wait=%v",
				tag, r.URL.Path, resp.StatusCode, attempt+1, maxRetries+1,
				headerWait.Round(time.Millisecond))
		}
		// The body is wrapped so the stream's ending (clean, silent-gap idle
		// kill, or upstream wall-clock cut) is measurable instead of only
		// surfacing as goproxy's stderr WARN.
		if isStream || resp.Header.Get("Content-Type") == "text/event-stream" {
			// 流式：body 是活的，本次尝试的 context 绝不能取消（上面也没给它 deadline）
			resp.Body = watchStream(tag, r.URL.Path, resp.Header.Get("Content-Type"),
				resp.StatusCode, len(bodyBytes), resp.Body)
			return resp, nil
		}

		if resp.StatusCode >= 500 {
			io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
			resp.Body.Close()
			cancelAttempt() // 头尾都收完了，这时候取消才安全
			lastErr = fmt.Errorf("API error (status %d)", resp.StatusCode)
			if clientCtx.Err() != nil {
				break
			}
			continue
		}

		body, readErr := io.ReadAll(resp.Body)
		resp.Body.Close()
		// 关键：必须在 ReadAll 之后才取消。曾经在 RoundTrip 一返回就 cancel，
		// 结果把还在读的响应体掐成 "truncated upstream response: context canceled"。
		cancelAttempt()
		if readErr != nil {
			lastErr = fmt.Errorf("truncated upstream response: %w", readErr)
			// 这里曾经无条件 continue：context.Canceled 也被当成「可重试的上游故障」，
			// 于是客户端早就走了，网关还在替它重试两轮，最后补一条 502 进日志。
			// 实测一次会话攒出 100 条 /v1internal:listExperiments → 502，全是这个来源。
			if !isRetryablePassthroughError(readErr) {
				log.Printf("[%s] Passthrough %s: body read aborted, not retrying (%v)",
					tag, r.URL.Path, lastErr)
				break
			}
			continue
		}

		if len(body) >= 2 && body[0] == 0x1f && body[1] == 0x8b {
			gr, gzErr := gzip.NewReader(bytes.NewReader(body))
			if gzErr == nil {
				decompressed, derr := io.ReadAll(gr)
				gr.Close()
				if derr == nil && len(decompressed) > 0 {
					body = decompressed
				}
			}
		}

		resp.Header.Del("Content-Encoding")
		resp.ContentLength = int64(len(body))
		resp.Body = io.NopCloser(bytes.NewBuffer(body))
		return resp, nil
	}

	return nil, lastErr
}

// passthroughWithRetry is the retry-hardened raw passthrough used by every
// handler fallback. On exhausted attempts it surfaces a 502 instead of the
// silent nil response that left the client staring at a dead upstream with no
// feedback.
// CanceledMarkerHeader 标记「这个 502 是客户端自己走掉造成的」。
// / 回到 main.go 的 OnResponse 才能把它记成 RESP-CANCEL 而不是错误：
// / 请求方从没看到过这个状态码，算进错误率只会淹没真实故障。
const CanceledMarkerHeader = "X-AGL-Client-Canceled"

func passthroughWithRetry(tag string, r *http.Request, bodyBytes []byte, ctx *goproxy.ProxyCtx, maxRetries int) (*http.Request, *http.Response) {
	resp, err := roundTripWithRetry(tag, r, bodyBytes, ctx, maxRetries)
	if err != nil {
		if errors.Is(err, context.Canceled) {
			log.Printf("[%s] Passthrough aborted: client canceled (%v)", tag, err)
			canceled := goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Client canceled")
			canceled.Header.Set(CanceledMarkerHeader, "1")
			return r, canceled
		}
		log.Printf("[%s] Passthrough error: %v", tag, err)
		return r, goproxy.NewResponse(r, "text/plain", http.StatusBadGateway, "Upstream error")
	}
	return r, resp
}
