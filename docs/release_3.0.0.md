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
