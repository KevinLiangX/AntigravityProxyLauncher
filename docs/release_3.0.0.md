# 3.0.0：删掉整个注入层 —— 启动时注入，磁盘上什么都不留

## 为什么是重大版本

2.x 的前提是「Antigravity 不认系统代理」，所以必须用 `libAntigravityTun.dylib` 把域名改写成
FakeIP（`198.18.0.0/15`）、在 `connect()` 里接管、再配一个 root 的 SNI 分流器监听 `127.0.0.1:443`。

Antigravity 2.39 起，Go 写的 `language_server` 自己会解代理
（`sysproxy.FromEnvironmentOrOS`：**环境变量 → scutil 系统代理 → 直连**），Electron/Chromium
本来就跟随系统代理。**前提消失了，注入层该瘦身。**

再往后一步：**连 `Info.plist` 都不用改。** 3.0.0 改成启动瞬间注入：

- App 用 `NSWorkspace` 的 `OpenConfiguration.environment` 给进程一份 `HTTPS_PROXY`
  （IDE 则写它自己的 `http.proxy`），**目标应用的任何文件都不被修改**
- 不拷 dylib、不写 `DYLD_INSERT_LIBRARIES`、不 ad-hoc 重签名
- 不开 FakeIP（不再和 mihomo 的 `fake-ip-range` 抢 `198.18.0.0/15`）
- 不装 root SNI 分流器，不监听 443
- 不改系统代理、不改 hosts、不往钥匙串装根证书 —— 作用域只有这一个进程

于是那些只为「往别人包里塞东西」而存在的代码整体删除：`SigningService`、
`FakeIPBypassService`、`MigrationService`、`PatchVerificationService`、
`PatchedAppHealthService`、`libAntigravityTun.dylib` 及其 18 处引用。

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
| `LaunchService.launchOriginalAppWithGatewayEnvironment`（新主路径） | 启动瞬间注入环境变量；已运行的同 bundle 实例会先拒绝启动并提示关闭 |
| `IDEProxySettingsService` | IDE 走自己的 `http.proxy`；启动后按网关日志确认是否真的接管 |
| `PatchService`（重写，614 → 230 行） | 只剩 CLI wrapper：复制真二进制 + 写环境变量脚本，**不再注入 dylib、不再重签名** |
| `CLIPatchHealthService`（原 `PatchedAppHealthService`） | 只判 wrapper：存在、可执行、元数据版本匹配、脚本头是我们的 |
| `ProxyDeliveryMode` | 收敛为「App：启动注入」/「CLI：wrapper」两路；`< 2.39` 判为不支持而不是回退注入 |
| `AppStatus` / `MenuBarAppStatus` | 删掉「修复版」概念，改为 `readyToLaunch` / `needsWrapper` / `wrapperReady` / `unsupportedVersion` |
| 删除 | OAuth 登录栈（1378 行）、`libAntigravityTun` 工程与 dylib、`legacy_scripts/`、`tools/*` 草稿 |
| `scripts/build_universal.sh` | 不再构建 dylib；构建前清理输出目录（xcodebuild 增量拷贝不会删已移除的资源） |

## 兼容矩阵

| 目标 | 形态 | 说明 |
|---|---|---|
| Antigravity **≥ 2.39** | 启动注入（环境变量） | Go 组件按 环境变量 → scutil → 直连 解析代理 |
| Antigravity IDE **≥ 2.10** | 启动注入（`http.proxy`） | VS Code 分支不读 `HTTPS_PROXY`，只认自己的设置 |
| Antigravity **< 2.39** / IDE **< 2.10** | **不支持** | UI 直接提示升级；不再提供 dylib 兜底 |
| CLI（`agy`） | wrapper（条件 export） | Go 程序只读 `ProxyFromEnvironment`，连系统代理都不看 |
| CLI（`codex`） | 占位 | 尚未接入，UI 显示「随后版本支持」 |

## 升级说明

1. 从 2.8.x 升上来后**不需要再修复**：App 目标不再有修复产物，点「启动应用」即可。
2. 旧的 `~/Applications/Antigravity_Unlocked.app` 可以删掉；想留着的话用
   `scripts/agl_minimal_patch.sh revert /path/to/X.app` 把 `Info.plist` 还原成官方形态。
3. 老版本 CLI wrapper（含 `DYLD_INSERT_LIBRARIES` 的那份）需要重新生成一次：
   点「生成 wrapper」即可，新版脚本只 export 环境变量。
4. 想确认某个 App 副本是否还带着旧补丁：
   `scripts/agl_minimal_patch.sh status /Applications/Antigravity.app`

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

## 档位路由（routing_signals 接线）

`llm_router` 原先只会按**关键词**猜用户在说什么；3.0.0 起先读**结构事实**，判断不了才退回关键词。

判定顺序（越硬越靠前，命中即不再往下猜）：

| 顺序 | 信号 | 档位 | 说明 |
|---|---|---|---|
| 1 | 模型名后缀 `@tier` / `X-Route-Tier` | 指定值 | 客户端说了算 |
| 2 | 请求里有 image part | `vision` | 视觉模型是唯一选项 |
| 3 | 请求体估算 token ≥ 60000 | `long` | 装不进普通窗口 |
| 4 | 范围词（整个/全部/everywhere…）、数量词+名词 | `long` | 「这活要扫全库」 |
| 5 | 设计词（架构/重构/并发/权衡…） | `strong` | |
| 6 | 琐碎词（格式化/加注释/rename…） | `cheap` | 刻意严进，误降级代价高 |
| 7 | 排障词（报错/崩溃/为什么…） | `mid` | |
| 8 | 都没有 | `mid` | 宁可多花钱不降级 |

配置方式：给 `llm_router.rules` 里的规则加 `"tier"` 字段（与 `keywords` 互斥），按档位命中：

```json
"llm_router": {
  "default_provider_id": "local-vllm",
  "default_model": "杭州DeepSeek1017",
  "rules": [
    { "tier": "long",   "target_provider_id": "local-vllm", "target_model": "杭州DeepSeek1017", "enabled": true },
    { "tier": "strong", "target_provider_id": "local-vllm", "target_model": "北京DeepSeek1017", "enabled": true },
    { "keywords": ["重构"], "target_provider_id": "local-vllm", "target_model": "杭州DeepSeek1017", "enabled": true }
  ]
}
```

没有 `tier` 规则的配置**行为完全不变**：档位判定只在规则 `target_provider_id` 为 `llm_router`
时才会发生，其余请求连信号都不抽取。

每次决策都能解释，日志里带档位与命中原因：

```
[LLMRouter] Signals: tier=long reason=scope:整个 tokens=33 turns=1 image=false tools=false
[LLMRouter] Tier match "long" -> provider=local-vllm model=杭州DeepSeek1017

[LLMRouter] Signals: tier=cheap reason=trivial:格式化 tokens=31 turns=1 ...
[LLMRouter] Signals: tier=strong reason=explicit tokens=27 turns=1 ...     ← 模型名 @strong
```

隔离环境实测四条路径（`http=200`，真实转译）：

```
把整个仓库的日志统一改一遍      → tier=long    reason=scope:整个
这个架构设计怎么权衡一致性和性能  → tier=strong  reason=design:架构
帮我格式化一下这个函数          → tier=cheap   reason=trivial:格式化
随便聊聊天气（model 带 @strong）→ tier=strong  reason=explicit
```

## Antigravity IDE：走 `http.proxy`，不用 dylib

IDE 是 VS Code 分支，注入口和主 App 完全不同：

| 目标 | 认什么 | 实测 |
|---|---|---|
| Antigravity 主 App | `HTTPS_PROXY` 环境变量（Go language_server） | ✅ |
| Antigravity IDE | VS Code `http.proxy` 设置（Electron/Chromium `session.setProxy`） | ✅ |

把 `HTTPS_PROXY` 给 IDE，网关**零连接**（Chromium 不读该变量）。反过来给它
`http.proxy` 就能接管。启动器因此对 IDE 只做一件事：合并写入三行。

```json
"http.proxy": "http://127.0.0.1:18081",
"http.proxySupport": "override",
"http.proxyStrictSSL": false
```

- 位置：`~/Library/Application Support/Antigravity IDE/User/settings.json`
- 备份：首次写入前的快照存为 `settings.json.agl.bak`
- 幂等：已是目标值就不再改写
- 含注释等非严格 JSON 时**不改写**，改为提示手动加入三行
- 回滚：优先只删这三个键（保住用户之后的编辑），解析失败才回落整文件备份

`proxyStrictSSL: false` 是明确取舍：Chromium 不认 `SSL_CERT_FILE` / `NODE_EXTRA_CA_CERTS`，
要用网关的 MITM 只能关校验。范围是「该 IDE 进程的所有 HTTPS」；因为代理只在
`127.0.0.1` 可达，风险面限于本机进程。换成系统钥匙串信任会影响整机，未采用。

### 版本判据

两条产品线的版本号**不能互相比较**：

```
Antigravity   2.40.0  → 阈值 (2, 39)：≥ 即免注入
Antigravity IDE 2.10.0 → 阈值 (2, 10)：≥ 走 settings.json
```

拿主 App 的表去套 IDE 会把 2.10 判成「低于 2.39、必须修复」——这是实测踩过的误判。
所以 `ProxyDeliveryMode` 里两条线各用各的阈值。低于阈值时**直接判不支持**（UI 提示升级）：
3.0.0 已经没有 dylib 退路，假装能修只会让用户点了启动发现模型静默走直连。
版本读不到时仍放行一次（让网关日志去证明有没有流量），而不是拦在门口。

### 生效确认

不用 lsof 查端口：IDE 走 Chromium Network Helper，连接是瞬时的，12 轮采样全空，
拿它判定必然误报。改为读网关日志增量，找只有 IDE 会连的主机
（`antigravity-ide-auto-updater` / `open-vsx.org` / `marketplace.visualstudio.com`）：

- 命中 → 记 `IDE 已确认走本地网关`
- 没命中 → 记「未自动确认」，**不报失败**（只认确认与未知，不猜失败）

手动核对：

```bash
tail -f ~/.config/antigravity/mitm_proxy.log | grep -iE "cloudcode|LLMRouter"
```

## 移除 Gemini 目标（BREAKING）

Gemini 不需要我们：

| 测试 | 结果 |
|---|---|
| 给 `HTTPS_PROXY=127.0.0.1:18081` 启动，等 25s | 网关**零连接**（它不读环境变量） |
| 同时观测 Clash | `lh3.googleusercontent.com:443 ← Gemini`，读系统代理 |

也就是说它本来就能走系统代理正常访问，我们的接管对它既不必要也不可行
（per-app 只能靠 dylib + root SNI 分流器，而它打的是 `gemini.google.com` 的
web 接口，不是 `cloudcode-pa` 的 `/v1internal`，模型映射那套翻译器也不适配）。

因此 3.0.0 移除：

- `TargetApp.gemini` 及全部分支（目标列表里不再出现）
- `SNIRedirectService`（root 443 分流器）与 `tools/sni_redirect`（7.2 MB）
- `FakeIPBypassService.applyForGemini`、`configureGeminiSpecialPermissions`
- `compatibility.json` 的 `com.google.GeminiMacOS` 规则
- 构建脚本里的 sni_redirect 构建/打包步骤

附带收益：不再需要 root 常驻进程，不再碰 `/etc/hosts` 与系统钥匙串。

**升级注意**：2.x 装过的 root 分流器可能还留在系统里，清理：

```bash
scripts/uninstall_legacy_sni.sh   # 卸载 LaunchDaemon + 删除 plist/二进制
```

## agy 验证：映射本来就生效

`agy` 曾被认为「能连但没映射」。实测（`agy --log-file` + 网关日志）：

```
agy 自身日志: 15 次 https://daily-cloudcode-pa.googleapis.com
网关:         Intercepted: daily-cloudcode-pa/v1internal:streamGenerateContent
              Detected model: claude-sonnet-5-5-medium
              Rule matched → 杭州DeepSeek1017 @ local-vllm-33CBB65E
```

它与主 App 打同一个端点、同一套 `/v1internal` 协议，所以 wrapper 里的
`export HTTPS_PROXY` 已经足够。

顺带排除一个猜想：`aicode.googleapis.com`（曾出现 534 次隧道）**不需要**加进
MITM 白名单——把它加进去跑 `agy -p` 结果完全一致，回滚后映射照常。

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
