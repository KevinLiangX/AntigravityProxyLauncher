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
