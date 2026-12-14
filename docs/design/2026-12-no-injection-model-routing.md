# 方案（v2）：去注入化 + 保留模型映射 —— 以「hosts 定向 + 443 MITM」为主线

- 状态：草案 v2（Draft）
- 分支：`feat/no-injection-model-routing`
- 基线：v2.8.3，目标客户端 Antigravity 2.39.0（`com.google.antigravity`，Electron + Go `language_server`）
- 日期：2026-12-10
- v2 变更：**撤回 v1 的"全局系统代理"路线**。本机存在 aTrust(Sangfor SDP) + Tailscale + 企业 SSL 审计，改全局 HTTP 代理必然污染它们的隧道与 DNS，属于不可接受方案（见 §1.1）。

---

## 0. 一句话结论

1. **不需要 dylib 注入**：Antigravity 2.39 的 Go `language_server` 读 macOS 系统代理、Electron 跟随系统代理——但反过来，**为了不碰 aTrust，我们也不该改系统代理**。
2. 因此主线改为：**用 `/etc/hosts` 把 3 个 Google AI 域名指向 `127.0.0.1`，由 root 常驻监听 `127.0.0.1:443` 终止 TLS，再交给现有网关做映射**。这是本机**爆炸半径最小**的接入方式——只影响这几个域名，不碰路由、不碰 DNS 服务器、不碰 aTrust 的 utun/pf、不碰 Tailscale。
3. 代价：需要**一次**管理员操作（装自签 CA 到系统钥匙串 + 403 行 hosts 块 + 443 监听），且这台有企业 SSL 审计的机器上，新增根证书本身是一个合规信号（§8）。
4. 仍需自签 CA：现在用的 goproxy CA **私钥硬编码在公开库源码里**，不能作为信任根（§4）。

---

## 0.1 决策更新（2026-12-14，实测后定稿）

v2 的「hosts + 443」已被**实测替代**。定稿方案是 **A：最小注入（只写 `LSEnvironment` 环境变量）**：

- 实测（Antigravity 2.40.0 副本，`DYLD_INSERT_LIBRARIES` 已删除、无 dylib 加载）：
  真实对话请求命中规则并转译成功——`claude-sonnet-5-5-medium -> 杭州DeepSeek1017 @ local-vllm`，
  `ToolsCount=23`，`stream end status=200 chunks=4`。
- 依据：Go `language_server` 的代理解析顺序是 **env → scutil → direct**，env 一旦写进
  `LSEnvironment` 就精确覆盖系统代理，作用域仅该 App。
- 因此 §2 的路线表里 **B（hosts+443）与 A（系统代理）都不采用**，仅作为无注入约束下的备选留档；
  §3、§7.1、§7.3 中 L1/L2/L3（hosts/CA/front）不再实施。
- 保留的必要面只有三样：网关（18081）、`LSEnvironment` 里 6 个变量、以及网关自己的自签 CA 计划（§4，P2）。
- 系统侧零改动：不动系统代理、不动 hosts、不装系统根证书、无 root 守护、不动 aTrust/Tailscale。

## 1. 为什么可以放弃注入（证据，v1 保留）

| 结论 | 证据来源 |
|---|---|
| Go `language_server` 读 macOS 系统代理 | 二进制含 `google3/third_party/jetski/go_utils/sysproxy.FromEnvironmentOrOS` / `loadOSProxyConfig` / `parseMacScutilProxy`；运行时 3 条 `language_server → 127.0.0.1:7897`，目标正是 `daily-cloudcode-pa.googleapis.com` |
| Chromium 跟随系统代理 | Electron 默认行为；本机 `scutil --proxy` 为 7897，`*-pa.googleapis.com`、`clients4.google.com` 均出现在 mihomo 连接表 |
| TUN 关闭时业务可用 | `tun.enable=false`；`utun5` 无地址无默认路由；同期 `streamGenerateContent` 正常返回 |
| 网关可作普通代理工作 | 实测：`example.com` 经旁路网关隧道 200；`daily-cloudcode-pa...fetchAvailableModels` 经 MITM 拿到真实 Google 401 |

**TLS 信任是唯一必须解决的"注入替代品"**：现在靠 `Info.plist` 的 `SSL_CERT_FILE` / `NODE_EXTRA_CA_CERTS` 给 Go/Node，靠 dylib 的 `SecTrustEvaluate*` 给 Chromium。

### 1.1 环境约束（本条推翻了全局系统代理）

本机实测：

```
/Library/sangfor/SDP/aTrust.app/.../aTrustXtunnel        (root, 常驻)
com.sangfor.aTrustDaemon / aTrustTunnel / aTrustTunnelWatchDog / aTrustUninstallMonitor
utun7: 2.0.0.1/32 + 10/16 + 10.1.11/24 + 10.1.12.x ...     (大量内网路由)
/etc/hosts: 127.0.0.1 localhost.sangfor.com.cn            (aTrust 自己就在用 hosts 回环)
scutil --dns: tail10f4c7.ts.net → 100.100.100.100          (Tailscale MagicDNS)
```

结论：

- **改 Wi-Fi 的 HTTP/HTTPS 代理 = 把 aTrust、Tailscale、内网访问全部塞进 Clash 节点**。bypass 列表里的 `10/8`、`172.16/12`、`192.168/16`、`2.0.0.1/32` 只能覆盖一部分，Tailscale 的 `100.64/10` 与 MagicDNS 名字、企业按域名分流的资源都不在覆盖内。
- 这台机器上**不能**用"全局系统代理"这种杠杆，无论它多么省事。
- 但 `/etc/hosts` 才是本机已经在用的、精度最高的杠杆（aTrust 自己就把 `localhost.sangfor.com.cn` 指到 127.0.0.1），且只影响被点名的域名。

---

## 2. 三条可用路线与选型

| 路线 | 改什么 | aTrust/Tailscale 影响 | 需要注入？ | 结论 |
|---|---|---|---|---|
| **A. 系统代理 → 网关** | `networksetup` 改 Wi-Fi 服务代理 | ❌ 高（全局劫持） | 否 | **本机不适用**（仅无零信任客户端的机器可选） |
| **B. hosts 定向 + 443 MITM** | `/etc/hosts` 3 条 + `127.0.0.1:443` root 监听 + 系统 CA | ✅ 无（路由/DNS/隧道都不动） | 否 | **主线** |
| **C. 最小注入（只写环境变量）** | `Info.plist` 的 `LSEnvironment`：`HTTPS_PROXY` + `SSL_CERT_FILE` + `NODE_EXTRA_CA_CERTS` | ✅ 无（只影响该 App 进程） | 是（只改 plist，不注入 dylib） | **验证用快速通道** / B 的兜底 |
| D. PAC 按域名分流 | 系统 PAC | ⚠️ 中（仍改系统代理配置） | 否 | 不可用：**Go 侧不解析 PAC**（二进制无 `findProxyForURL` / `AutoConfigURL`），模型调用照样直连 |

选型：**先 C 验证、再 B 落地**。C 用 1 小时验证"映射链路在 2.39 上仍然成立"（风险最低，因为它是现在已验证机制的最小化），B 用 1–2 天换掉注入。

---

## 3. 目标架构（B：hosts 定向 + 443 MITM）

```
App（原始 .app，未修改）
  │  ① 系统解析器读 /etc/hosts：
  │     generativelanguage.googleapis.com
  │     cloudcode-pa.googleapis.com
  │     daily-cloudcode-pa.googleapis.com
  │        → 127.0.0.1
  ▼
127.0.0.1:443  agl-front（root 常驻，替换现有 sni_redirect）
  │  ② 读 ClientHello 的 SNI 得到真实域名
  │  ③ 用自签 CA 为 SNI 现场签发叶子证书，terminate TLS
  │  ④ 明文 HTTP/1.1 转发到 127.0.0.1:18081（带 Host、保留原始头）
  ▼
mitm_proxy :18081（用户态，launchd，逻辑不变）
  │  ⑤ 按 host/path 分派 handler → 规则匹配 → 改写 model
  ▼
上游 socks5 127.0.0.1:7897（Clash，域名寻址）
  │  ⑥ Clash 按域名选节点（规则/出口地区完全不变）
  ▼
真实 Google / provider（CodeBuddy / 本地 vLLM）

其余所有流量：不走此路径，与今天完全一致。
```

关键不变量：

1. **不修改 App**，不写 `DYLD_INSERT_LIBRARIES`，不装 `Info.plist` 环境变量。
2. **不动系统代理、不动路由表、不动 DNS 服务器、不动 aTrust 的 utun/pf、不动 Tailscale**。
3. 只有 3 个域名的解析结果被改写；其余域名连解析都不受影响。
4. 网关（18081）**必须用域名寻址上游**——因为 hosts 已把域名指向 127.0.0.1，若网关本地解析就会自环。当前上游是 `socks5://127.0.0.1:7897`，Clash 远端解析域名，天然规避自环。

> 为什么是 3 个而不是 4 个：`api.openai.com` / `api.anthropic.com` 也在这台机器上被其他工具使用，把它们指到 127.0.0.1 会连带影响别的开发工具。只映射 Antigravity 实际会打的 Google AI 域名。

---

## 4. CA 必须换自签（v1 保留，是本方案的前置条件）

- 现用 CA 是 `github.com/elazarl/goproxy` 的内置静态 CA，**私钥 `CA_KEY` 硬编码在公开库源码**（`goproxy@v1.8.4/certs.go:77`）。作为"进程内 env 信任"尚可接受，作为**系统信任根**不可接受——等于给全世界一把能签任何站点的钥匙。
- 改为：首启生成独立 CA，`~/.config/antigravity/mitm_ca.key`（`0600`）+ `mitm_ca.pem`；只把证书指纹写进 patch metadata；`agl-front` 与网关共用这一份。

---

## 5. 模型映射在新架构下如何成立

映射逻辑一行不改，只是流量入口从"dylib 改写 connect"换成"hosts + 443 终止"：

| 环节 | 现状 | 新架构 |
|---|---|---|
| 识别 AI 域名 | `main.go:29-34` + `mitm.hosts` | 由 hosts + SNI 直接确定，比子串匹配更准 |
| 协议识别 | `handler/registry.go`，host/path 判定 | 不变 |
| 规则匹配 | `config.FindMatchingRule` + `llm_router` 关键词 | 不变 |
| 转译/改写 | `translator/*`、`provider/openai.go` | 不变 |
| 目录窗口改写 | `handler/model_window.go` 改 `fetchAvailableModels` | 不变（hosts 覆盖后，Chromium 侧目录请求也会进来） |
| TLS 信任 | `SSL_CERT_FILE` / dylib `SecTrustEvaluate` | 系统钥匙串里的自签 CA（Go 与 Chromium 同一来源） |

---

## 6. 已完成的实测（v1 保留）

```
# 旁路网关（18099，上游 socks5 7897，配置用现行 proxy_config.json）
curl -x http://127.0.0.1:18099 https://example.com
→ http=200                      # 非白名单域名：纯隧道

curl -x http://127.0.0.1:18099 --cacert ~/.config/antigravity/goproxy_ca.pem \
     -X POST https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels
→ http=401 + Google 真实 JSON   # 白名单域名：MITM + 上游转发均正常
```

仍未验证的两项（见 §13）：443 终止路径本身的实现，以及 Chromium 是否真的会访问这 3 个域名。

---

## 7. 改动清单（B 路线）

### 7.1 新增/改造：`agl-front`（根进程，443 终止）

| # | 内容 |
|---|---|
| F1 | 现 `tools/sni_redirect` 只做 SNI 嗅探 + 纯 TCP 隧道；升级为：SNI → 用自签 CA 签发叶子证书 → `tls.Server` 终止 → HTTP/1.1 转发至 `127.0.0.1:18081` |
| F2 | 保留其现有运维形态：`/Library/PrivilegedHelperTools/com.antigravity.aglfront` + LaunchDaemon（`RunAtLoad`/`KeepAlive`），日志仍落 `/Library/Logs/AntigravityProxy/` |
| F3 | 上游健康检查：18081 不可用时向客户端回 502 并打日志（**不要**回落到直连，否则表现为"偶发未映射"） |
| F4 | 安装/卸载由 Launcher 执行（现 `SNIRedirectService` 已具备 osascript 提权 + sha256 比对重装 + `uninstall()`，需把 `uninstall()` 真正接上） |

### 7.2 网关 `tools/mitm_proxy`

| # | 内容 | 理由 |
|---|---|---|
| G1 | 新增"明文入口"分支：接受来自 443 前端的 HTTP/1.1 请求，按 `Host` 分派到现有 handler（当前只处理 CONNECT 与非 CONNECT 反向代理两种形态） | 443 前端转发过来的就是明文 |
| G2 | 自签 CA（`config/ca.go`），替代 goproxy 内置静态 CA | §4 |
| G3 | 监听收敛到 `127.0.0.1`（现在 `0.0.0.0`） | 避免成为局域网开放代理 |
| G4 | `GET /__agl/health`：版本、mitm hosts、规则数、上游、CA 指纹 | 现有健康检查只有 TCP 端口探测 |
| G5 | `shouldMitm` 去掉 `strings.Contains`（`main.go:56`） | `api.openai.com.<evil>` 会被误判 |
| G6 | 反向代理分支补 `Proxy` / `RoundTripper`（`main.go:429`） | 回落透传时 nil 解引用 |
| G7 | `IsModelRoutingEnabled` 解析失败返回 `false`（`config/config.go:458-474`） | 现在解析错返回 true，静默"以为开了映射" |
| G8 | provider `api_key` 支持 `keychain:` 引用 | 现在明文在 `model_routing.json` |

### 7.3 启动器 `launcher/Sources`

| # | 内容 |
|---|---|
| L1 | 新增 `HostsFileService`：以块标记（`# >>> antigravity-routing`）写入/更新/删除 3 条记录；原子写 + 备份 `/etc/hosts.agl.bak`；写入前校验块未被手工改动 |
| L2 | 新增 `MITMCAInstaller`：`security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain`；安装前后 `security verify-cert` 双向校验；按指纹卸载 |
| L3 | 改造 `SNIRedirectService` → `AglFrontService`（二进制/plist/日志/上游参数），把 `uninstall()` 接到清理流程 |
| L4 | `PatchService` 在 B 路线下**跳过**全部注入动作（dylib、`LSEnvironment`、`SUEnableAutomaticChecks`、SNI 旧参数），只保留可选的"原样启动" |
| L5 | `PatchedAppHealthService` 增加三项判定：hosts 块是否完整、CA 是否已信任、443 前端与 18081 是否都在跑 |
| L6 | `LauncherDoctor` 增加一键盘点：三项目标状态 + aTrust/Tailscale 存在性提示 + 443 端口占用者识别 |
| L7 | 清理入口：hosts 块、CA、front、网关、`~/.config/antigravity/*` 全量可逆 |

### 7.4 退役（可删）

- `AntigravityTun` 的 `connect` / `getpeername` / `close` interpose 与整段 FakeIP（`FakeIP.hpp`、共享内存映射、`fake_ip.exclude_processes`）。
- `proxy_config.json` 的 `fake_ip.*`。
- 流水线里"注入 dylib / 拷 dylib 到各 Helper / 重签整包"的分支（保留代码但默认不执行，作为 D 兜底模式）。
- 文档里 pf/route/TUN 的历史段落标注"已废弃"。

---

## 8. 安全与合规（本机重点）

| 面 | 措施 |
|---|---|
| 新增根证书 | 自签（非公开私钥）；仅在 System keychain 一条；安装/卸载都记审计日志；**明确告知：这台机器有企业 SSL 审计，新增根证书可能触发合规/EDR 告警** |
| 私钥 | `0600`，不进仓库/日志/更新包；只暴露指纹 |
| 443 端口 | 仅 `127.0.0.1`；只接受 SNI 属于 3 个白名单域名的连接，其它 SNI 一律拒绝并计数（防止被当成通用本地代理） |
| 明文段 | 443 前端 → 18081 是回环明文，需校验来源端口/进程（同 uid 校验），并禁止 18081 被非本机访问 |
| 密钥 | provider key 进 Keychain，`model_routing.json` 只留引用 |
| 可观测 | `dump_stream` / `dump_rpc` 仍为标记文件开关，上限 8MB/16MB |

---

## 9. 失效模式与回滚

| 失效 | 表现 | 处理 |
|---|---|---|
| hosts 块被清/被改 | 直连 Google → 映射静默失效（聊天照常，模型没换） | 健康检查发现块缺失 → 告警并可一键重写；模型调用失败时日志有明确标记 |
| 443 前端挂了 | 3 个域名全部连不上（因为 hosts 指向 127.0.0.1） | LaunchDaemon `KeepAlive`；**回滚必须同时移除 hosts 块**，这是本方案唯一的高危点 |
| CA 被移除/过期 | TLS 失败，全部 AI 调用失败 | 健康检查 `security verify-cert`；一键重装 |
| 网关 18081 挂了 | 前端回 502 | 前端 `KeepAlive` 之外，Launcher 探活并重启；不回落直连 |
| 443 被别的软件占用 | 前端起不来 | 启动前检测占用者（`lsof -iTCP:443`），与 aTrust/Tailscale 冲突时明确报错，不静默 |
| Antigravity 升级 | hosts 与 CA 不受影响；但 handler 的 host/path 判定可能失效 | 复用现有"版本漂移"检测；日志里 `[CONNECT]`/`404` 突变即告警 |

**回滚顺序（必须按此顺序）**：移除 hosts 块 → 停 443 前端 → 停网关 → 移除 CA。任何一步单独做都会留下"域名指向死端口"的状态。

---

## 10. 验证矩阵

| # | 场景 | 通过标准 |
|---|---|---|
| **V0** | **hosts 快验（30 分钟）**：只加 1 条 hosts（`daily-cloudcode-pa.googleapis.com → 127.0.0.1`）+ 临时 443 监听器，确认 LS 会连到本地 | `lsof -iTCP:443` 出现 `language_server` 连接；`/etc/hosts` 回滚后恢复原状 |
| V1 | 映射生效 | 日志出现 `[Gemini] Translating claude-sonnet-5-5-medium -> 杭州DeepSeek1017`，对话正常返回 |
| V2 | 旁路无影响 | aTrust 内网资源、Tailscale 主机、`*.nip.io` 控制台均正常；系统代理仍是 7897 未被改动 |
| V3 | 目录窗口改写 | `fetchAvailableModels` 返回目标模型 `maxTokens=262144`、`maxOutputTokens=8192` |
| V4 | 失效演练 | 停 443 前端 → 按 §9 顺序回滚 → 全机恢复；整个过程 aTrust 不断线 |
| V5 | CA 生命周期 | 移除信任 → AI 调用失败且日志可读；重装后恢复 |
| V6 | 无注入证明 | `otool -L` 无 Tun；`PlistBuddy Print :LSEnvironment` 为空；`vmmem`/`vmmap` 无 `AntigravityTun` |
| V7 | 端口冲突 | 先占用 443 再启动 → 明确报错并可回滚，不产生半成品状态 |

---

## 11. 里程碑

| 阶段 | 内容 | 预估 |
|---|---|---|
| **M0** | C 路线（只写 `LSEnvironment` 的最小注入）验证映射链路仍在 2.39 上成立 | 1 小时 |
| M1 | 网关：G2/G3/G4/G5/G6/G7 + `agl-front` 的 F1 原型（可用 `127.0.0.1:18443` 免提权调试） | 1.5 天 |
| M2 | 根进程化：F2/F4 + L1/L2/L3（hosts、CA、front 安装与卸载） | 1 天 |
| M3 | 联调 V0–V5 + V7，出灰度包 | 0.5 天 |
| M4 | 退役注入（L4）、文档校正、卸载完整性 | 0.5 天 |
| M5（可选） | G8 密钥进 Keychain、`AllowHTTP2` 评估、目录注入（评审 P0-1） | 1 天 |

---

## 12. 风险登记

| 风险 | 影响 | 缓解 |
|---|---|---|
| hosts 指向 127.0.0.1 而 443 前端不在 → 这 3 个域名完全不可用 | 中 | 前端用 LaunchDaemon `KeepAlive`；安装/卸载必须成对；提供"仅移除 hosts"的一键急救 |
| 新增系统根证书触发企业合规/EDR | 中高 | 自签 + 审计日志 + 显式告知；提供"不留 CA"的 C 路线作为替代 |
| 443 端口与 aTrust/Tailscale/其他本地服务冲突 | 中 | 启动前占用检测；冲突时明确失败，不自动抢占 |
| 前端成为新的单点（比系统代理小得多，但仍单点） | 低中 | `KeepAlive` + 健康探针 + 一键回滚 |
| Chromium 是否也访问这 3 个域名未知 | 中 | V0 阶段用 hosts + 抓连接确认；若访问，则 CA 必须系统级（本方案已按系统级设计） |
| Go 侧不解析 PAC、只认手动代理项 | 信息 | 已确认，故彻底放弃 A/D 路线 |
| 上游条款/账号风险 | 中 | 用户自担，README 免责声明保留 |

---

## 13. 未决问题

- **U1**：Chromium 侧是否真会连 `generativelanguage` / `cloudcode-pa`（决定 CA 是否必须系统级，也决定 V1 是否需要覆盖 UI）。判定：V0 期间 `lsof -iTCP:443` 观察连接进程名。
- **U2**：Antigravity 是否对这几个域名启用 QUIC/HTTP3（若启用，443 上的 TCP 监听会被绕过；目前 Clash `udp` 未接管，需观察）。
- **U3**：`agl-front` 用 Go 还是复用现有二进制改造（倾向改造，代码量小、运维形态不变）。
- **U4**：hosts 块与 aTrust 自己的 `localhost.sangfor.com.cn` 共存是否有冲突（预期无，但需一次实测）。
- **U5**：自签 CA 轮换周期与指纹同步（`patch_metadata` 里已有漂移检测机制，可复用）。

---

## 14. 备选与取舍（更新）

| 方案 | 结论 |
|---|---|
| A 系统代理全局 | **本机放弃**（aTrust/Tailscale 必然受影响）；无零信任客户端的机器仍可用，作为"零提权路线"保留 |
| B hosts + 443 MITM | **主线** |
| C 最小环境变量注入 | 验证通道与兜底；不注入 dylib、不改系统，唯一代价是改 App 的 Info.plist |
| D PAC | 放弃：Go 侧不解析 PAC |
| E 现状（FakeIP + dylib + root 443） | 仅保留给 Gemini 与老版本客户端 |
