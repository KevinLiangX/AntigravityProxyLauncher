package handler

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
)

// 客户端（Cloud Code / language_server）在大请求上会带 Content-Encoding: gzip 发请求体。
// 这份压缩字节交给 json.Unmarshal 必然失败，模型名就"认不出来"，请求被静默透传给
// Google——模型映射完全不参与，而日志里只会有一行 Intercepted。用户侧看到的就是
// "配置明明写了，怎么还在用 Opus"。
//
// decodeRequestBody 把可解压的请求体解成明文，并同步清掉 Content-Encoding /
// Content-Length，让后续的"识别模型 → 转译 → 转发"都作用在同一份明文上；
// 无法解压的编码（br 等）原样返回，交由调用方按透传处理。
func decodeRequestBody(r *http.Request, body []byte, tag string) []byte {
	if len(body) == 0 {
		return body
	}
	enc := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Encoding")))
	if enc == "" || enc == "identity" {
		return body
	}

	var decoded []byte
	var err error
	switch {
	case strings.Contains(enc, "gzip"):
		var zr *gzip.Reader
		zr, err = gzip.NewReader(bytes.NewReader(body))
		if err == nil {
			decoded, err = io.ReadAll(zr)
			zr.Close()
		}
	case strings.Contains(enc, "deflate"):
		var zr io.ReadCloser
		zr, err = zlib.NewReader(bytes.NewReader(body))
		if err == nil {
			decoded, err = io.ReadAll(zr)
			zr.Close()
		}
	default:
		log.Printf("[%s] Unsupported request encoding %q — passing through without routing", tag, enc)
		return body
	}

	if err != nil || len(decoded) == 0 {
		log.Printf("[%s] Failed to decode %q request body (%v) — passing through without routing", tag, enc, err)
		return body
	}

	log.Printf("[%s] Decoded %s request body: %d → %d bytes", tag, enc, len(body), len(decoded))
	r.Header.Del("Content-Encoding")
	r.Header.Del("Content-Length")
	r.ContentLength = int64(len(decoded))
	r.Header.Set("Content-Length", strconv.Itoa(len(decoded)))
	return decoded
}

// decodeAndDetectFlatModel 是 OpenAI / Anthropic 两种"顶层 model 字段"格式的
// 唯一入口：先解压（必要时），再取模型名。返回的 body 必须被调用方继续沿用，
// 否则后续转译会作用在压缩字节上。没认出模型时返回空串，由调用方走
// logUnrecognizedBody + 原文透传。
func decodeAndDetectFlatModel(r *http.Request, body []byte, tag string) ([]byte, string) {
	body = decodeRequestBody(r, body, tag)
	var detect struct {
		Model string `json:"model"`
	}
	if err := json.Unmarshal(body, &detect); err != nil {
		return body, ""
	}
	return body, detect.Model
}

// logUnrecognizedBody 是"这条请求没认出模型、即将原样透传"的唯一出口。
// 三个 handler 都必须走它：静默透传是上一次 gzip 事故的成因，任何一条绕过
// 模型映射的请求都必须在日志里留下可追的证据。
func logUnrecognizedBody(tag string, r *http.Request, body []byte) {
	log.Printf("[%s] No model field in body — passthrough without routing (size=%d, path=%s, content-type=%q, encoding=%q, top-keys=%v)",
		tag, len(body), r.URL.Path, r.Header.Get("Content-Type"), r.Header.Get("Content-Encoding"), jsonTopKeys(body, 10))
}

// jsonTopKeys 返回 JSON 对象的前 n 个顶层键，用于在没有 model 字段时定位请求的
// 真实形状（压缩体解不开时返回 nil）。只读，不改变任何字节。
func jsonTopKeys(body []byte, n int) []string {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil
	}
	keys := make([]string, 0, len(raw))
	for k := range raw {
		keys = append(keys, k)
	}
	if len(keys) > n {
		keys = keys[:n]
	}
	return keys
}
