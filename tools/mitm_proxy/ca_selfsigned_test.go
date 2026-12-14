package main

import (
	"crypto/x509"
	"encoding/pem"
	"os"
	"path/filepath"
	"testing"

	"github.com/elazarl/goproxy"
)

// 自签 CA 的核心不变量：
//   1. 幂等 —— 重启不能换 CA，否则已经合并进信任库的那份立刻失效；
//   2. 私钥 0600；
//   3. 默认不启用，仍是 goproxy 内置 CA（行为与 2.x 一致）。

func TestEnsureSelfSignedCAIsIdempotent(t *testing.T) {
	dir := t.TempDir()

	_, der1, _, err := ensureSelfSignedCA(dir)
	if err != nil {
		t.Fatalf("首次生成失败: %v", err)
	}
	_, der2, certPEM, err := ensureSelfSignedCA(dir)
	if err != nil {
		t.Fatalf("二次读取失败: %v", err)
	}

	if sha256Hex(der1) != sha256Hex(der2) {
		t.Fatalf("重复调用生成了不同的 CA：%s vs %s", sha256Hex(der1), sha256Hex(der2))
	}

	block, _ := pem.Decode(certPEM)
	if block == nil {
		t.Fatal("证书 PEM 无法解码")
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatalf("证书解析失败: %v", err)
	}
	if !cert.IsCA {
		t.Error("生成的证书 IsCA=false，无法签叶子证书")
	}
	if cert.NotAfter.Year() < 2030 {
		t.Errorf("CA 有效期过短: %s", cert.NotAfter)
	}
}

func TestSelfSignedCAKeyIsPrivate(t *testing.T) {
	dir := t.TempDir()
	if _, _, _, err := ensureSelfSignedCA(dir); err != nil {
		t.Fatalf("生成失败: %v", err)
	}

	info, err := os.Stat(filepath.Join(dir, "mitm_ca.key"))
	if err != nil {
		t.Fatalf("私钥不存在: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Errorf("私钥权限应为 0600，实际 %o", perm)
	}

	certInfo, err := os.Stat(filepath.Join(dir, "mitm_ca.pem"))
	if err != nil {
		t.Fatalf("证书不存在: %v", err)
	}
	if perm := certInfo.Mode().Perm(); perm != 0o644 {
		t.Errorf("证书权限应为 0644，实际 %o", perm)
	}
}

func TestEnsureSelfSignedCARegeneratesWhenKeyCorrupt(t *testing.T) {
	dir := t.TempDir()
	_, der1, _, err := ensureSelfSignedCA(dir)
	if err != nil {
		t.Fatalf("生成失败: %v", err)
	}

	if err := os.WriteFile(filepath.Join(dir, "mitm_ca.key"), []byte("not a key"), 0o600); err != nil {
		t.Fatal(err)
	}

	_, der2, _, err := ensureSelfSignedCA(dir)
	if err != nil {
		t.Fatalf("损坏后应重新生成，实际报错: %v", err)
	}
	if sha256Hex(der1) == sha256Hex(der2) {
		t.Error("私钥损坏时应换新 CA，实际复用了旧的")
	}
}

func TestApplyCADefaultsToBuiltin(t *testing.T) {
	t.Setenv("AGL_SELF_SIGNED_CA", "")
	t.Setenv("GOPROXY_CA_FILE", "")
	mitmCAConfig = nil

	info := applyCA()

	if info.Source != "builtin" {
		t.Fatalf("默认应为 builtin，实际 %q", info.Source)
	}
	if mitmCAConfig != nil {
		t.Error("默认不应覆盖 goproxy 的 TLS 配置工厂")
	}
	if info.Warning == "" {
		t.Error("内置 CA 应带出「私钥在公开库」的告警")
	}
	if string(activeCACertPEM) != string(goproxy.CA_CERT) {
		t.Error("默认应导出 goproxy 内置 CA")
	}
}

func TestApplyCASelfSigned(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("ANTIGRAVITY_CONFIG_DIR", dir)
	t.Setenv("AGL_SELF_SIGNED_CA", "1")
	t.Setenv("GOPROXY_CA_FILE", "")
	mitmCAConfig = nil

	info := applyCA()

	if info.Source != "self-signed" {
		t.Fatalf("应启用自签 CA，实际 %q（warning: %s）", info.Source, info.Warning)
	}
	if mitmCAConfig == nil {
		t.Error("自签模式下必须挂上 TLS 配置工厂")
	}
	if _, err := os.Stat(filepath.Join(dir, "mitm_ca.pem")); err != nil {
		t.Errorf("CA 证书未落盘: %v", err)
	}
	if info.SHA256 == sha256Hex(goproxy.GoproxyCa.Certificate[0]) {
		t.Error("仍在用内置 CA，自签未生效")
	}
}

func TestApplyCACombinedFile(t *testing.T) {
	dir := t.TempDir()
	_, _, certPEM, keyPEM, err := generateCA()
	if err != nil {
		t.Fatalf("生成测试 CA 失败: %v", err)
	}
	combined := filepath.Join(dir, "combined.pem")
	if err := os.WriteFile(combined, append(append([]byte{}, certPEM...), keyPEM...), 0o600); err != nil {
		t.Fatal(err)
	}

	t.Setenv("AGL_SELF_SIGNED_CA", "")
	t.Setenv("GOPROXY_CA_FILE", combined)
	mitmCAConfig = nil
	defer func() { mitmCAConfig = nil }()

	info := applyCA()

	if info.Source != "file" {
		t.Fatalf("应使用文件 CA，实际 %q（warning: %s）", info.Source, info.Warning)
	}
	if mitmCAConfig == nil {
		t.Error("文件模式下必须挂上 TLS 配置工厂")
	}
}

func TestApplyCAFallsBackWhenFileBroken(t *testing.T) {
	dir := t.TempDir()
	broken := filepath.Join(dir, "broken.pem")
	if err := os.WriteFile(broken, []byte("garbage"), 0o600); err != nil {
		t.Fatal(err)
	}

	t.Setenv("AGL_SELF_SIGNED_CA", "")
	t.Setenv("GOPROXY_CA_FILE", broken)
	mitmCAConfig = nil

	info := applyCA()

	if info.Source != "builtin" {
		t.Fatalf("配置损坏应回退 builtin，实际 %q", info.Source)
	}
	if info.Warning == "" {
		t.Error("回退时应说明原因")
	}
}
