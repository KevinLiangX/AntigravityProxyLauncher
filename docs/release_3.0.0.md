# 3.0.0：注入层重塑 —— 从 FakeIP 全量注入降到「只写环境变量」

## 为什么是重大版本

2.x 的前提是「Antigravity 不认系统代理」，所以必须用 `libAntigravityTun.dylib` 把域名改写成
FakeIP（`198.18.0.0/15`）、在 `connect()` 里接管、再配一个 root 的 SNI 分流器监听 `127.0.0.1:443`。

Antigravity 2.39 起，Go 写的 `language_server` 自己会解代理
（`sysproxy.FromEnvironmentOrOS`：**环境变量 → scutil 系统代理 → 直连**），Electron/Chromium
本来就跟随系统代理。**前提消失了，注入层该瘦身。**

3.0.0 因此把默认形态改成 **仅 `Info.plist` 的 `LSEnvironment` 环境变量**：

- 不拷 dylib、不写 `DYLD_INSERT_LIBRARIES`
- 不开 FakeIP（不再和 mihomo 的 `fake-ip-range` 抢 `198.18.0.0/15`）
- 不装 root SNI 分流器，不监听 443
- 不改系统代理、不改 hosts、不往钥匙串装根证书 —— 作用域只有这一个 App

## 实测依据

Antigravity 2.40.0 副本，删除 `DYLD_INSERT_LIBRARIES`、`lsof` 确认 dylib 加载数为 0：

```
[Gemini] Detected model: claude-sonnet-5-5-medium
[Gemini] Rule matched: claude-sonnet-5-5-medium -> 杭州DeepSeek1017 @ local-vllm
[Translator] Translated Gemini request: Model=杭州DeepSeek1017, ToolsCount=23
[OpenAI:local-vllm] Request: model=杭州DeepSeek1017, stream=true, tools=23
[Gemini] stream end: status=200 bytes=1535 chunks=4 dur=200ms state=clean
```

同一次会话里 `gemini-3.5-flash-lite`（无规则）正常 passthrough 到真实 Google，两条路互不干扰。

## 变更清单

| 位置 | 变更 |
|---|---|
| `PatchService.prefersEnvironmentOnlyRouting`（新增） | 目标为 app bundle 且版本 ≥ 2.39 时启用最小注入 |
| `PatchService.embedRuntimeAssets()` | 最小注入下不再复制 `libAntigravityTun.dylib` |
| `PatchService.rewriteInfoPlist()` | 最小注入下 `LSEnvironment` 只含代理/信任库/配置 6 个变量 |
| `PatchService.patch()` | Antigravity 系列不再调用 `FakeIPBypassService.applyForTunnelApps()`，不再安装 SNI 分流器 |
| `PatchedAppHealthService` | 健康判定分「环境变量模式 / dylib 模式」；前者校验 `HTTPS_PROXY` 指向本地网关、`SSL_CERT_FILE` 存在，不再误报"缺少 dylib" |
| `scripts/agl_minimal_patch.sh`（新增） | 命令行 `apply / status / revert`，可对任意副本单独打/撤最小注入 |
| `docs/design/2026-12-no-injection-model-routing.md`（新增） | 四条接入路线的取舍记录与实测数据 |

## 兼容矩阵

| 目标 | 形态 | 说明 |
|---|---|---|
| Antigravity / Antigravity IDE **≥ 2.39** | **最小注入（新默认）** | 环境变量 → 网关 18081 |
| Antigravity / IDE **< 2.39** | 旧形态（dylib + FakeIP） | 那些版本不读系统代理 |
| Gemini | 旧形态（dylib + root SNI 443） | Network.framework 内建连，`connect` 拦不到 |
| CLI（`agy` / `codex`） | 不变（wrapper 内条件 export） | — |

## 升级说明

1. 从 2.8.x 升上来后需要**重新修复一次**：老的 `_Unlocked.app` 里还留着 dylib 与 `DYLD_INSERT_LIBRARIES`。
2. 修复完成后 `vmmap` / `lsof` 里不应再出现 `libAntigravityTun.dylib`；`Info.plist` 的 `LSEnvironment` 应只有 6 个变量。
3. 想手动验证某个副本：`scripts/agl_minimal_patch.sh status /path/to/X.app`，回滚用 `revert`。

## 自签 CA（可选，**默认关闭**）

网关 MITM 需要目标进程信任一张 CA。2.x 用的是 goproxy 内置 CA，而它的私钥
`CA_KEY` 是硬编码在公开库源码里的（`goproxy@v1.8.4/certs.go:77`）。只要信任范围
被限制在注入进程的 `SSL_CERT_FILE` 内，风险有限；但任何人把这套 CA 装进系统钥匙串，
就等于把"能签任意站点"的钥匙公开了。

3.0.0 的网关已经能自己生成 CA，但**默认不启用**，行为与 2.x 完全一致。

| 开关 | 效果 |
|---|---|
| 不设 | 使用 goproxy 内置 CA（默认） |
| `AGL_SELF_SIGNED_CA=1` | 首启生成 `~/.config/antigravity/mitm_ca.pem` + `mitm_ca.key`(0600)，之后复用 |
| `GOPROXY_CA_FILE=<path>` | 使用给定的合并 PEM（同一文件内 cert + key），优先级高于自签 |

幂等性：CA 存在且未过期就复用，不会每次启动换一张——否则已合并进信任库的那份立刻失效。
私钥损坏或临近过期（7 天内）才会重新生成。

生效状态可以直接看：

```bash
curl -s http://127.0.0.1:18081/__agl/health | python3 -m json.tool | grep -A6 '"ca"'
```

```json
"ca": {"source":"self-signed","sha256":"e1df8fe165784138...",
       "subject":"AntigravityProxyLauncher / Antigravity Local Gateway CA",
       "not_after":"2036-12-14T08:23:07Z","cert_path":".../goproxy_ca.pem"}
```

**切换顺序（顺序错会让目标进程握手失败）**：

1. 给网关设 `AGL_SELF_SIGNED_CA=1` 并重启，确认 `ca.source=self-signed`；
2. 让 Launcher 重建信任库（把新的 `goproxy_ca.pem` 合并进 `combined_ca.pem`）；
3. 再启动目标 App —— `SSL_CERT_FILE` 路径不变，但内容已含新 CA。

过渡期建议 `combined_ca.pem` 里**同时保留**新旧两张 CA，等确认无回退再清理。

实测（`/tmp/aglca` 隔离目录）：

```
issuer=O=AntigravityProxyLauncher, CN=Antigravity Local Gateway CA
subject=O=GoProxy untrusted MITM proxy Inc, CN=daily-cloudcode-pa.googleapis.com
Verify return code: 0 (ok)
http=200  →  data: {"response":{"candidates":[{"content":{"parts":[{"text":"Hi"}] ...
```

## 已知限制

- **Chromium 侧不进网关**：它读系统代理（7897），所以 UI 里的模型目录不是「窗口改写后」的视图；
  真正发起的模型调用由 `language_server` 完成，映射不受影响。
- **遥测**（`play.googleapis.com` 等）走隧道或直连，不进映射，与 2.x 一致。
- 映射依赖本地 provider 可用（本例是 `localhost:8089` 的 vLLM）；provider 掉了会在网关日志里报错，
  客户端表现为请求失败，不会静默回落。

## 回滚

```bash
# 单个副本回到打补丁前
scripts/agl_minimal_patch.sh revert /path/to/X.app
```

整体回退：检出 `v2.8.3-macos` 重新构建安装，并按 2.8.3 的流程重新修复。
