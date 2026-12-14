package main

// 自签 CA：在网关侧替换 goproxy 的内置 CA。
//
// 为什么需要：goproxy 的 `CA_CERT` / `CA_KEY` 是硬编码在公开库源码里的
// （goproxy@v1.8.4/certs.go:36-77），私钥人人都有。当信任只存在于被注入进程的
// `SSL_CERT_FILE` 时风险有限；但只要有人把这套 CA 装进系统钥匙串，就等于给全世界
// 一把能签任何站点的钥匙。
//
// 默认行为**不变**：不设开关时仍用 goproxy 内置 CA，既有补丁包不受影响。
// 打开方式（任一）：
//   AGL_SELF_SIGNED_CA=1     首次启动生成本机 CA，之后复用
//   GOPROXY_CA_FILE=<path>   使用给定的合并 PEM（同一文件里 cert + key）
//
// 生成文件：
//   ~/.config/antigravity/mitm_ca.pem    CA 证书（0644，供合并进信任库）
//   ~/.config/antigravity/mitm_ca.key    CA 私钥（0600，绝不外传）

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/elazarl/goproxy"
)

// caInfo 描述当前生效的 CA，供日志与 /__agl/health 报告。
type caInfo struct {
	Source   string `json:"source"`    // builtin | file | self-signed
	SHA256   string `json:"sha256"`    // 叶子 CA 证书 DER 的 SHA-256
	Subject  string `json:"subject"`   // CN/O 摘要，便于人眼核对
	NotAfter string `json:"not_after"` // 到期时间（RFC3339）
	CertPath string `json:"cert_path"` // 导出的证书路径
	Warning  string `json:"warning,omitempty"`
}

// activeCA 是进程级当前 CA 信息，健康检查直接读它。
var activeCA caInfo

// activeCACertPEM 是当前需要导出给 Launcher 的证书 PEM。
var activeCACertPEM []byte

// mitmCAConfig 是 goproxy 签叶子证书时调用的 TLS 配置工厂。
// goproxy 只从 ConnectAction.TLSConfig 取它（proxy.go 没有可覆盖的字段），
// 所以这里存成包级变量，由 conditionalMitm 在返回 MitmConnect 时挂上去。
var mitmCAConfig func(host string, ctx *goproxy.ProxyCtx) (*tls.Config, error)

func caConfigDir() string {
	if dir := strings.TrimSpace(os.Getenv("ANTIGRAVITY_CONFIG_DIR")); dir != "" {
		return dir
	}
	return filepath.Join(os.Getenv("HOME"), ".config", "antigravity")
}

func selfSignedCAEnabled() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("AGL_SELF_SIGNED_CA"))) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

// applyCA 决定实际使用的 CA，并让 proxy 用它签叶子证书。
//
// 返回的 info 会写进 activeCA；导出用的 PEM 写进 activeCACertPEM。
// 任何失败都回退到内置 CA 并记 warning——网关不能因为 CA 问题起不来。
func applyCA() caInfo {
	// 1) 显式指定合并 PEM：cert 与 key 在同一个文件里。
	if path := strings.TrimSpace(os.Getenv("GOPROXY_CA_FILE")); path != "" {
		if cert, der, err := loadCombinedCA(path); err == nil {
			mitmCAConfig = goproxy.TLSConfigFromCA(cert)
			activeCACertPEM = cert.Certificate[0]
			info := describeCA("file", der)
			info.CertPath = path
			return info
		} else {
			goproxyCAWarning = fmt.Sprintf("GOPROXY_CA_FILE 无法使用（%v），已回退内置 CA", err)
		}
	}

	// 2) 自签：生成或复用本机 CA。
	if selfSignedCAEnabled() {
		cert, der, certPEM, err := ensureSelfSignedCA(caConfigDir())
		if err == nil {
			mitmCAConfig = goproxy.TLSConfigFromCA(cert)
			activeCACertPEM = certPEM
			info := describeCA("self-signed", der)
			info.CertPath = filepath.Join(caConfigDir(), "mitm_ca.pem")
			return info
		}
		goproxyCAWarning = fmt.Sprintf("自签 CA 生成失败（%v），已回退内置 CA", err)
	}

	// 3) 默认：goproxy 内置 CA（行为与 2.x 一致）。
	activeCACertPEM = goproxy.CA_CERT
	leaf, err := x509.ParseCertificate(goproxy.GoproxyCa.Certificate[0])
	if err != nil {
		return caInfo{Source: "builtin", Warning: appendWarning("内置 CA 解析失败")}
	}
	info := describeCA("builtin", goproxy.GoproxyCa.Certificate[0])
	info.Warning = appendWarning("内置 CA 私钥硬编码在公开库中，长期使用应切到 AGL_SELF_SIGNED_CA=1")
	_ = leaf
	return info
}

// goproxyCAWarning 累积 CA 相关的告警，由调用方打印。
var goproxyCAWarning string

func appendWarning(msg string) string {
	if goproxyCAWarning == "" {
		return msg
	}
	return goproxyCAWarning + "；" + msg
}

func describeCA(source string, der []byte) caInfo {
	info := caInfo{Source: source, SHA256: sha256Hex(der)}
	if cert, err := x509.ParseCertificate(der); err == nil {
		info.Subject = strings.TrimSpace(cert.Subject.CommonName)
		if org := strings.Join(cert.Subject.Organization, "/"); org != "" {
			info.Subject = org + " / " + info.Subject
		}
		info.NotAfter = cert.NotAfter.UTC().Format(time.RFC3339)
	}
	return info
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// loadCombinedCA 读取单文件内的 cert + key（tls.X509KeyPair 要求同一份 PEM 里两者都有）。
func loadCombinedCA(path string) (*tls.Certificate, []byte, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, nil, err
	}
	cert, err := tls.X509KeyPair(data, data)
	if err != nil {
		return nil, nil, err
	}
	if len(cert.Certificate) == 0 {
		return nil, nil, fmt.Errorf("%s 中没有证书", path)
	}
	return &cert, cert.Certificate[0], nil
}

// ensureSelfSignedCA 读取已有 CA；不存在或已失效则在 dir 下生成新的。
//
// 幂等：文件存在且可解析、未过期、确实是 CA 时原样复用，不重新生成——
// 否则每次启动都会换 CA，已经合并进信任库的那份立即失效。
func ensureSelfSignedCA(dir string) (*tls.Certificate, []byte, []byte, error) {
	certPath := filepath.Join(dir, "mitm_ca.pem")
	keyPath := filepath.Join(dir, "mitm_ca.key")

	if cert, der, certPEM, err := loadExistingCA(certPath, keyPath); err == nil {
		return cert, der, certPEM, nil
	}

	cert, der, certPEM, keyPEM, err := generateCA()
	if err != nil {
		return nil, nil, nil, err
	}

	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, nil, nil, err
	}
	if err := os.WriteFile(certPath, certPEM, 0o644); err != nil {
		return nil, nil, nil, err
	}
	// 私钥先以 0600 创建；先删后写避免沿用旧文件的宽权限。
	_ = os.Remove(keyPath)
	if err := os.WriteFile(keyPath, keyPEM, 0o600); err != nil {
		return nil, nil, nil, err
	}
	return cert, der, certPEM, nil
}

func loadExistingCA(certPath, keyPath string) (*tls.Certificate, []byte, []byte, error) {
	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return nil, nil, nil, err
	}
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, nil, nil, err
	}
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, nil, nil, err
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return nil, nil, nil, err
	}
	if !leaf.IsCA {
		return nil, nil, nil, fmt.Errorf("已存在的证书不是 CA")
	}
	if time.Now().After(leaf.NotAfter.Add(-7 * 24 * time.Hour)) {
		return nil, nil, nil, fmt.Errorf("已存在的 CA 即将或已经过期")
	}
	return &cert, cert.Certificate[0], certPEM, nil
}

func generateCA() (*tls.Certificate, []byte, []byte, []byte, error) {
	// 3072-bit RSA：生成耗时约 0.3–1s，只在首次启动时发生；
	// 叶子证书由 goproxy 在进程内缓存签发，握手时不再生成密钥。
	key, err := rsa.GenerateKey(rand.Reader, 3072)
	if err != nil {
		return nil, nil, nil, nil, err
	}

	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return nil, nil, nil, nil, err
	}

	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   "Antigravity Local Gateway CA",
			Organization: []string{"AntigravityProxyLauncher"},
		},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.AddDate(10, 0, 0),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLen:            0,
		MaxPathLenZero:        true,
	}

	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return nil, nil, nil, nil, err
	}

	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})

	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	return &cert, der, certPEM, keyPEM, nil
}
