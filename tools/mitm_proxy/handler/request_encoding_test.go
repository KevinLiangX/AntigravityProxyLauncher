package handler

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"net/http"
	"strconv"
	"testing"
)

func gzipped(t *testing.T, payload []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if _, err := zw.Write(payload); err != nil {
		t.Fatalf("gzip write: %v", err)
	}
	if err := zw.Close(); err != nil {
		t.Fatalf("gzip close: %v", err)
	}
	return buf.Bytes()
}

// 回归：带 Content-Encoding: gzip 的请求体曾经完全不参与模型识别，
// 因为压缩字节喂给 json.Unmarshal 必然失败，请求被静默透传给上游。
func TestDecodeRequestBody_GzipIsInspectable(t *testing.T) {
	plain := []byte(`{"model":"claude-opus-5-5-medium","request":{}}`)
	req, _ := http.NewRequest(http.MethodPost, "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent", nil)
	req.Header.Set("Content-Encoding", "gzip")
	req.Header.Set("Content-Length", "999")

	got := decodeRequestBody(req, gzipped(t, plain), "Test")

	if !bytes.Equal(got, plain) {
		t.Fatalf("decoded body mismatch: got %q, want %q", got, plain)
	}
	if enc := req.Header.Get("Content-Encoding"); enc != "" {
		t.Fatalf("Content-Encoding should be cleared after decoding, got %q", enc)
	}
	if req.ContentLength != int64(len(plain)) {
		t.Fatalf("ContentLength = %d, want %d", req.ContentLength, len(plain))
	}
	if hdr := req.Header.Get("Content-Length"); hdr != strconv.Itoa(len(plain)) {
		t.Fatalf("Content-Length header = %q, want %d", hdr, len(plain))
	}
	// 解码后必须能被模型识别逻辑读到。
	h := &GeminiHandler{}
	if model := h.extractModelFromBody(got); model != "claude-opus-5-5-medium" {
		t.Fatalf("model not extracted after decode: %q", model)
	}
}

func TestDecodeRequestBody_Deflate(t *testing.T) {
	plain := []byte(`{"model":"x"}`)
	var buf bytes.Buffer
	zw := zlib.NewWriter(&buf)
	_, _ = zw.Write(plain)
	_ = zw.Close()

	req, _ := http.NewRequest(http.MethodPost, "https://api.anthropic.com/v1/messages", nil)
	req.Header.Set("Content-Encoding", "deflate")
	if got := decodeRequestBody(req, buf.Bytes(), "Test"); !bytes.Equal(got, plain) {
		t.Fatalf("deflate decode mismatch: %q", got)
	}
}

// br 没有标准库实现：必须原样返回并保留头，交由调用方透传，不能假装解开了。
func TestDecodeRequestBody_UnsupportedEncodingPassesThrough(t *testing.T) {
	body := []byte{0x1b, 0x2a, 0x00}
	req, _ := http.NewRequest(http.MethodPost, "https://api.anthropic.com/v1/messages", nil)
	req.Header.Set("Content-Encoding", "br")

	got := decodeRequestBody(req, body, "Test")
	if !bytes.Equal(got, body) {
		t.Fatalf("unsupported encoding must pass through unchanged")
	}
	if req.Header.Get("Content-Encoding") != "br" {
		t.Fatalf("Content-Encoding must be preserved for passthrough")
	}
}

// 解不开的 gzip（坏字节）也必须原样返回，不能把半个身体转给上游。
func TestDecodeRequestBody_CorruptGzipPassesThrough(t *testing.T) {
	corrupt := []byte("not-actually-gzip")
	req, _ := http.NewRequest(http.MethodPost, "https://api.anthropic.com/v1/messages", nil)
	req.Header.Set("Content-Encoding", "gzip")

	got := decodeRequestBody(req, corrupt, "Test")
	if !bytes.Equal(got, corrupt) {
		t.Fatalf("corrupt gzip must pass through unchanged, got %q", got)
	}
	if req.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("Content-Encoding must be preserved when decoding failed")
	}
}

// OpenAI / Anthropic 走同一个"顶层 model"识别入口：gzip 体也必须认出模型。
func TestDecodeAndDetectFlatModel_Gzip(t *testing.T) {
	plain := []byte(`{"model":"claude-opus-5-5-thinking","messages":[]}`)
	req, _ := http.NewRequest(http.MethodPost, "https://api.anthropic.com/v1/messages", nil)
	req.Header.Set("Content-Encoding", "gzip")

	body, model := decodeAndDetectFlatModel(req, gzipped(t, plain), "Anthropic")
	if model != "claude-opus-5-5-thinking" {
		t.Fatalf("model = %q, want claude-opus-5-5-thinking", model)
	}
	if !bytes.Contains(body, []byte("claude-opus-5-5-thinking")) {
		t.Fatalf("returned body must carry the decoded content, got %q", body)
	}
}

func TestDecodeAndDetectFlatModel_NoModelField(t *testing.T) {
	req, _ := http.NewRequest(http.MethodPost, "https://api.openai.com/v1/chat/completions", nil)
	if _, model := decodeAndDetectFlatModel(req, []byte(`{"messages":[]}`), "OpenAI"); model != "" {
		t.Fatalf("model should be empty when body has no model field, got %q", model)
	}
}
