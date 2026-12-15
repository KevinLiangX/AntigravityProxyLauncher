# Antigravity Proxy Launcher

**把 Antigravity / Claude Code 里的 Claude 调用，按规则转译到你自选的模型厂商**（DeepSeek、OfoxAI、CodeBuddy、TokenRouter、本地 Ollama/vLLM/LM Studio）——同一套对话、同一个客户端，账单换成另一家的。

当前版本：**3.0.0**（[发布说明](release-notes/v3.0.0-macos.md) · [设计文档](docs/design/2026-12-no-injection-model-routing.md)）

代理是手段，不是目的：Launcher 起一个本地 MITM 网关（`127.0.0.1:18081`），把目标应用发出的 AI 请求接住、识别模型、按你的规则转译成目标厂商的格式，再转发出去。至于「怎么让应用的请求走到这个网关」——3.0.0 只做启动时注入，不改文件、不重签名，这一节已经退化成一行环境变量。

---

## 模型映射能做什么

| 能力 | 说明 |
|---|---|
| 三种源格式 → 任意 OpenAI 兼容厂商 | `anthropic → openai`、`gemini → openai`、`openai → openai`，含流式与工具调用 |
| **五档自动分流** | `cheap` / `mid` / `strong` / `long` / `vision`，按请求的**结构事实**判定：带图必 `vision`、输入超 60k 必 `long`、客户端显式指定优先 |
| 关键词分流（LLM Router） | 规则命中则路由，未命中走默认模型；档位规则优先于关键词 |
| 规则字段 | 源模型匹配名、目标厂商与模型、上下文窗口、最大输出 |
| 热重载 | 「保存并应用」走 `SIGHUP`，配置立即生效，**网关不重启、对话不中断** |
| 目录缓存 | 拉取厂商模型清单并缓存，界面里的模型下拉不用每次等网络 |
| 每一次路由都可解释 | 判定结果带 `Reason` 写进日志，出问题能追到是哪条信号命中的 |

为什么"结构事实"而不是让模型猜任务难度：图片、token 数、客户端声明是请求里**可以直接读到**的，判错率为零；而用 embedding 或小模型做语义分档，实测准确率只有 33% / 42%，低于这套规则层。路由档位刻意按**能力与成本**划分，不按任务主题。

拦截域名（默认，可在 `proxy_config.json` 的 `mitm.hosts` 增补）：

```
api.anthropic.com        api.openai.com        generativelanguage.googleapis.com
cloudcode-pa.googleapis.com                    daily-cloudcode-pa.googleapis.com
```

只有命中白名单才 MITM 解密，其余流量原样隧道透传——日志里能直接看到 `MITM intercept` 与 `Tunnel passthrough` 两条不同的行。

---

## 代理交付：怎么把请求导进来

早期版本为了这一步做过一整套注入（复制 App、注入 dylib、改 `Info.plist`、重签名、FakeIP 改写）。3.0.0 把它全删了，因为目标应用自己开始认配置了。现在只剩一行环境变量的量级：

| 曾经做过 | 现在 |
|---|---|
| 复制 `Antigravity.app` 成 `Antigravity_Unlocked.app` | 不复制，直接用原件 |
| 往副本里塞 `libAntigravityTun.dylib` + `DYLD_INSERT_LIBRARIES` | 不注入，无 dylib |
| 改写 `LSEnvironment` / 重新 `codesign` | 不改 Info.plist、不动签名 |
| 设系统代理、改 hosts、往钥匙串装根证书 | 一律不碰 |
| 监听 443 做 SNI 分流 | 不监听任何特权端口 |
| FakeIP 网段改写 + `connect()` 拦截 | 不需要 |

原因很简单：Antigravity 2.39 起，Go 写的 `language_server` 自己会解代理（环境变量 → `scutil` → 直连）；IDE 是 VS Code 分支，读它自己的 `http.proxy`。既然目标已经认配置，注入层就没有意义了——**这一节的复杂度归零，项目的重点才完整地落到模型映射上**。

**作用域只有那一个进程**，所以不会和 aTrust / Tailscale / Clash 的系统级代理打架——这也是本项目一开始就不做全局代理的原因。

---

## 支持矩阵

| 目标 | 接入方式 | 需要版本 | 磁盘改动 |
|---|---|---|---|
| Antigravity | 启动时注入 `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` + CA 变量 | **≥ 2.39** | 无 |
| Antigravity IDE | 写入它自己的 `settings.json`（`http.proxy` / `http.proxySupport` / `http.proxyStrictSSL`） | **≥ 2.10** | 仅 IDE 的 `settings.json` |
| `agy` CLI | 生成 wrapper：`exec` 前 export 代理变量 | 任意 | `~/.antigravity/antigravity/bin/` |
| `codex` CLI | 随后版本支持（当前为占位） | — | — |

低于门槛的版本不会退回注入，界面会直接提示升级。

---

## 快速开始

1. **下载**：到 [Releases](https://github.com/OpsinTech/AntigravityProxyLauncher/releases/latest) 取对应架构的 `.dmg`，拖入 `/Applications/`
2. **激活**：首次打开会要求输入激活码（关注公众号，发送关键词「激活码」）。激活状态记在本机，之后不再询问
3. **起网关**：先确保代理客户端（Clash / Mihomo 等）在跑，默认上游为 `socks5://127.0.0.1:7897`；到「代理设置」改节点、点**检测**确认连通
4. **配模型映射**：**代理设置**里打开「模型映射」→ 到**模型映射**页填厂商 API Key、测试连接、加规则 → **保存并应用**
5. **启动**：回到「运行状态」，App 目标直接点**启动**；`agy` 这类 CLI 先点一次**生成 wrapper**

> 首次打开若提示「无法验证开发者」：
> ```bash
> xattr -cr /Applications/AntigravityProxyLauncher.app
> ```

---

## 功能概览

| 标签页 | 说明 |
|---|---|
| 模型映射 | **核心页**：厂商与 API Key、源模型 → 目标模型规则、五档分流、关键词路由，内置 DeepSeek / OfoxAI / CodeBuddy / TokenRouter 与本地 Ollama / vLLM / LM Studio |
| 运行状态 | 四个目标的状态总览与启停：Antigravity / IDE 直接启停，CLI 生成 wrapper 并验证 |
| 代理设置 | 上游节点（socks5 / http）、连通性检测、日志级别、模型映射总开关 |
| 系统诊断 | 网关状态、CA 信任库、所有日志与配置路径（可复制 / Finder 定位） |
| 偏好设置 | 外观、网关行为、更新检测 |

状态是实时的：CLI 的 wrapper 被官方更新覆盖、版本低于门槛、网关不可达，都会在对应行上直接显示。

---

## 命令行

`--verify-all` 是排障的第一站，四个目标逐个判定：

```bash
/Applications/AntigravityProxyLauncher.app/Contents/MacOS/AntigravityProxyLauncherCLI --verify-all
# antigravity      v2.40.0   免修复直启 (ready, no patch needed)
# antigravityIDE   v2.10.0   免修复直启 (ready, no patch needed)
# agy              v1.5.30   就绪 (ready)
# codex            未安装（已跳过）
```

| 命令 | 用途 |
|---|---|
| `--verify-all` | 逐个目标检查（版本、wrapper、网关） |
| `--doctor` | 检查当前目标是否可以启动 |
| `--target <id> --patch-and-launch` | 只对指定目标生成 wrapper，例如 `--target agy` |
| `--restart-gateway` | 按最新配置重启本地网关 |
| `--help` | 全部参数 |

---

## 运行时数据

网关与配置（`~/.config/antigravity/`）：

```
├── proxy_config.json          # 上游节点、日志级别、模型映射开关
├── settings.json              # 偏好设置与激活状态
├── model_routing.json         # 模型映射规则
├── mitm_proxy.log             # 网关日志（MITM / 模型识别 / 转译）
├── patch.log                  # wrapper 生成日志
└── (Go 网关 CA、合并信任库等)
```

CLI wrapper（只有 `agy` 会落盘）：

```
~/.local/bin/agy                    # 符号链接 → wrapper
~/.local/bin/agy.original           # 首次生成时备份的原文件
~/.antigravity/antigravity/bin/agy         # wrapper（只 export 环境变量后 exec）
~/.antigravity/antigravity/bin/agy-real    # 真二进制副本
```

Wrapper 全文没有 `DYLD` / `codesign` / `entitlements`，核心就三件事——关掉自动更新、指向网关、`exec` 真二进制（另外还会按需导出 `SSL_CERT_FILE` / `NODE_EXTRA_CA_CERTS` 让 Go 与 Node 信任网关 CA）：

```bash
export AGY_CLI_DISABLE_AUTO_UPDATE="1"
export HTTPS_PROXY="http://127.0.0.1:18081"
export NO_PROXY="127.0.0.1,localhost"
exec "$SCRIPT_DIR/agy-real" "$@"
```

---

## 常见问题

**点了启动，应用起来了但请求没进网关？**
该应用版本低于门槛（Antigravity < 2.39、IDE < 2.10）——升级即可，3.0.0 不再提供注入兜底。

**IDE 里代理生效了，但终端里 `git` / `curl` 没走代理？**
这是设计如此：IDE 的 `http.proxy` 只对 IDE 自己生效，不写系统代理。

**`agy` 提示「需要生成 wrapper」？**
官方自更新把 `~/.local/bin/agy` 换回了普通文件。点一次**生成 wrapper**，或 `--target agy --patch-and-launch`。

**报 `x509: certificate signed by unknown authority`？**
合并信任库不完整。`SSL_CERT_FILE` 对 Go 是替换语义——wrapper 只在证书数 ≥ 100 时才导出它，避免一份残缺库让所有 HTTPS 失效。到「系统诊断」里重建信任库。

**想彻底还原 CLI？**
删掉 `~/.antigravity/antigravity/`，把 `~/.local/bin/agy.original` 改名回 `agy`。

**2.x 留下的 `Antigravity_Unlocked.app` 怎么办？**
可以删。想留着也行，3.0.0 不再维护它；要还原成官方形态：

```bash
scripts/agl_minimal_patch.sh status /Applications/Antigravity.app
scripts/agl_minimal_patch.sh revert /Applications/Antigravity.app
```

---

## 二次开发

需要 Xcode 15+、Swift 5.10、[XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）、Go 1.24+。

```bash
bash scripts/build_universal.sh          # 本机双架构 DMG/ZIP → build_output/
bash scripts/build_macos_arch.sh arm64   # 单架构（CI 用的就是这条）
bash launcher/scripts/verify_release_artifacts.sh <zip> <dmg>
```

- `launcher/project.yml` 是工程唯一真源，`*.xcodeproj` 不提交，构建时由 XcodeGen 生成
- 生成 wrapper 的逻辑在 `launcher/Sources/Services/PatchService.swift`
- 网关是 `tools/mitm_proxy/`（Go，goproxy v1.8.4，MITM 白名单在 `proxy_config.json` 的 `mitm.hosts`）
- 打 `v*-macos` tag 会触发 CI 双架构构建并自动发 Release（正文取 `release-notes/<tag>.md`）

更多：[构建与分发指南](docs/app_build_distribution_guide.md) · [3.0.0 变更清单](docs/release_3.0.0.md)

---

## 免责声明

本项目仅供技术研究与学习使用，与 Google 无关。使用本工具产生的任何后果由使用者自行承担，请遵守目标服务的使用条款。
