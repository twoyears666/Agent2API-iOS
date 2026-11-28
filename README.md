# Agent2API iOS

把 [Agent2API](https://github.com/aimod-cc/Agent2API) 网关**跑在 iPhone / iPad 本机**上的移植层。

桌面端的形态是「Tauri 壳 + 网关库 + 插件**子进程**」：网关 `spawn` 插件的可执行文件，
用 stdin/stdout 管道跑帧协议。iOS 上这条路整条断掉 —— `posix_spawn` / `exec` 只认
App 签名内的二进制，从 bundle 里 `chmod +x` 再 exec 会被 AMFI 直接杀掉。

所以这里做两件事：

1. **插件以库的形式链进来**，管道换成 `tokio::io::duplex` 的内存管道；
2. 整个宿主（网关 + 插件）编成一个**静态库**，由 Swift 在 App 启动时拉起，
   监听 `127.0.0.1`，界面还是原来那个 Capacitor 手机端。

---

## 它长什么样

```
┌─────────────────────────── iOS App（同一个进程）───────────────────────────┐
│                                                                           │
│  WKWebView (Capacitor)          Swift                Rust 静态库           │
│  ┌──────────────────┐      ┌──────────────┐      ┌────────────────────┐   │
│  │ mobile/ 那套界面 │─HTTP→│ GatewayBridge│─────→│ agent2api_server   │   │
│  │ 界面在包里       │  ↑   │ 起/停网关    │ C ABI│  ├─ axum 127.0.0.1  │   │
│  └──────────────────┘  │   └──────────────┘      │  └─ plugin_host    │   │
│         ↑              │                         │       ↓ duplex     │   │
│         └──────────────┴─────────────────────────│  agent2api_providers│  │
│            http://127.0.0.1:34653               │  （34 家提供商）    │   │
│                                                 └────────────────────┘   │
└───────────────────────────────────────────────────────────────────────────┘
```

界面**不经过**网关托管（与 headless / Docker 形态不同）：它打在 App 包里，
跨源请求 `127.0.0.1`。网关的面板路由本来就对每个响应下发 `Access-Control-Allow-Origin: *`
（见 `server/http.rs: attach_cors`），所以这条链路不需要额外的 CORS 配置。

---

## 目录

| 路径 | 作用 |
| --- | --- |
| `src/lib.rs` | C ABI（`agent2api_ios_start` / `_stop` / `_running` / `_last_error`）+ 进程内启动器 |
| `src/bin/smoke.rs` | 本机（macOS）冒烟：走**同一条**启动路径，验证网关起来、插件在进程内装载 |
| `patches/` | 对两个上游仓库的补丁（见下） |
| `scripts/sync-upstream.sh` | 按钉死的提交取上游 + 打补丁 |
| `app/` | Swift 侧：`GatewayBridge` / `GatewayViewController` / C 头文件 |
| `.github/workflows/build-ios.yml` | 交叉编译 `aarch64-apple-ios` 静态库 |

---

## 为什么要补丁

本仓库**不 fork** 上游，而是「钉提交 + 打补丁」。补丁做的是把「子进程」抽象成
「可插拔的传输」，桌面端行为零改动：

**`patches/pack.patch`（插件包）**
- `provider-sdk` 新增 `Transport::Duplex` 与 `serve_transport()`；帧层本来就泛型，零改动
- 全局宿主句柄从 `OnceLock` 换成 `RwLock`：同一进程里网关会重启插件
- 进程内形态收到 `shutdown` 不能 `exit(0)`（会带走 App），改用 `Notify` 收尾
- 每个请求独立 `tokio::spawn` + 看门狗：插件 panic 不该炸掉宿主
- `providers` crate 拆成 `[lib]` + `[[bin]]`，`launch_in_process()` 返回内存管道
- iOS 上禁用两处外部子进程（`kiro` 的 CLI、`qoder` 的 UMID 组件）

**`patches/gateway.patch`（网关）**
- `ChildHandle::InProcess` / `ProcessRun::in_process`：进程内没有 pid 可杀
- `HostOptions.launcher` + `InProcessLauncher` trait + 全局注册槽
- `bootstrap::start_pack` 在注册了启动器时跳过「入口文件存在性 + chmod +x」
- `packages::register_bundled`：随包登记（不解包、不验签、无入口文件）
- `mobile/`：iPad 横屏把底部标签栏改成左侧细条（纯 CSS）

升级上游 = 改 `scripts/sync-upstream.sh` 里的 SHA、重生成补丁、跑一遍 CI。

---

## 构建

### CI（推荐）

`build-ios` 工作流做两件事：

1. `cargo build --release --target aarch64-apple-ios` → `libagent2api_ios_host.a`
2. `cargo run --bin smoke -- ../providers-pack` → **在本机 macOS 上真的把网关和插件跑起来**

第 2 步比第 1 步有价值：iOS 产物在 runner 上没法执行，而同一份代码编成 macOS 就能跑，
于是「进程内装载到底通没通」在 CI 里是可验证的，不是「编过了就算过」。

### 本机

交叉编译需要 iPhoneOS SDK。**只有 CommandLineTools 的机器编不了** ——
`ring` 的构建脚本会卡在 `xcrun --sdk iphoneos`（本项目里 `rustls` / `reqwest` 都依赖它）。
要么装完整 Xcode，要么用 CI。

本机可以跑冒烟（不需要 iOS SDK）：

```bash
./scripts/sync-upstream.sh          # 取上游 + 打补丁（上游放在兄弟目录）
cargo run --release --bin smoke -- ../providers-pack
```

预期输出（节选）：

```
[smoke] ✅ 启动成功，用时 852ms
[smoke] /health → 200 {"authRequired":true,...}
[smoke] 注册表里的包：["agent2api-providers"]
Plugin 插件包「agent2api-providers」v3.4.2 已加载，32 家提供商可用
[smoke] 全部通过
```

那行 `已加载，32 家提供商可用` 就是移植的验收点：**没有起任何子进程**。

---

## 接进 App

`app/README.md` 有完整步骤，摘要：

1. 把 `libagent2api_ios_host.a` 拖进 Xcode 工程（Link Binary With Libraries）
2. 把 `agent2api_ios.h` 加进 bridging header
3. `GatewayBridge.swift` / `GatewayViewController.swift` 加入 target
4. Storyboard 里 `CAPBridgeViewController` 的 Custom Class 改成 `GatewayViewController`
5. 把 CI 产出的 `agent2api-pack-resources/` 作为 `pack/` 目录加进 Copy Bundle Resources
6. `npm run build:ios` 生成 Web 产物

---

## 三种安装包

CI 每次跑完都会产出三份（同一份 `.app`，只是签名与安装方式不同）：

| 文件 | 大小 | 装法 |
| --- | --- | --- |
| `Agent2API-3.4.2-unsigned.ipa` | ~25 MB | AltStore / Sideloadly 用你自己的 Apple ID 重签后安装 |
| `Agent2API-3.4.2.tipa` | ~25 MB | TrollStore 直接打开安装（已 ldid ad-hoc 签名） |
| `Agent2API-3.4.2.deb` | ~24 MB | 越狱环境 `dpkg -i`，装到 `/Applications/Agent2API.app` |

下载：仓库的 **Actions → build-ios → 对应那次运行 → Artifacts**。

### 怎么选

| 形式 | 前提 | 代价 |
| --- | --- | --- |
| **ipa** | 免费 Apple ID 或付费开发者证书 | 免费 ID：7 天重签一次、最多 3 个 App；付费：1 年 |
| **tipa** | 系统版本在 TrollStore 支持范围内 | 需要先装 TrollStore；装上不过期、不掉签 |
| **deb** | 已越狱 | 权限最全，可配后台常驻；越狱本身有风险 |

三者功能完全一样 —— 区别只在签名和安装位置，所以可以随便换。

### 已验证到什么程度

- ✅ 网关 + 插件包在**同一进程**内启动（CI 里跑的是 macOS 版同一份代码）：
  `Plugin 插件包「agent2api-providers」v3.4.2 已加载，32 家提供商可用`
- ✅ `aarch64-apple-ios` 静态库编译通过，`.app` 链接成功
  （打包脚本会 `nm` 检查 `agent2api_ios_start` 真的在可执行文件里）
- ✅ `.app` 里 `pack/`（31 个文件）、`public/`（Web 产物）都在位
- ⚠️ **未验证**：真机启动。这台开发机没有 Xcode，跑不了模拟器/真机；
  第一次装机如果闪退，先看 `[Gateway]` 开头的日志。

---

## 出问题了看哪里

网关起不来时界面只会显示「网关没有启动。请从后台完全退出 App 后重新打开。」——
真正的信息在日志里：

**`Documents/Agent2API/gateway.log`**

用「文件」App（我的 iPhone → Agent2API）直接拖出来即可；装了 Filza 的话路径是
`/var/mobile/Containers/Data/Application/<UUID>/Documents/Agent2API/gateway.log`。

日志里同时有三种行，按出现顺序读就能定位到失败的那一步：

| 前缀 | 谁写的 | 内容 |
| --- | --- | --- |
| `[swift]` | `GatewayBridge.swift` | App 版本、机型、配置目录、每个候选端口的尝试结果与错误码 |
| `[ios-host]` | `src/lib.rs` | 启动各阶段的耗时、插件包复制与登记、错误码对应的文案、panic |
| `[Server]` `[Config]` `[Plugin]` … | 网关自身 | 端口、配置、插件装载（`插件包「…」已加载，N 家提供商可用`） |

错误码对照（`[swift]` 行里会带）：

| code | 含义 |
| --- | --- |
| -1 | home 参数为空 |
| -2 | 建配置目录失败（沙盒权限） |
| -3 | 网关初始化失败（开库 / 读配置 / 迁移） |
| -4 | 端口绑定失败（候选端口全被占） |
| -5 | 内部状态异常 |

日志文件超过 4 MB 会在下次启动时滚一份 `gateway.1.log`，只保留两代 ——
设备上导出几百 MB 的日志没有意义。

---

## 已知限制

| 场景 | 桌面端 | iOS |
| --- | --- | --- |
| 网关生命周期 | 随 App 常驻 | 随 App 前后台切换被挂起，回前台继续 |
| 插件 | 子进程，崩一个不连坐 | 同进程，靠 `tokio::spawn` + 看门狗隔离 |
| 局域网访问 | 可开 `0.0.0.0` | 只绑 `127.0.0.1`（手机不需要，且更安全） |
| 软件更新 | 自己下载安装包 | 只能跳 App Store / TestFlight |
| 外部子进程 | `kiro` CLI、`qoder` UMID 组件 | 不可用（已 `cfg` 掉，返回明确的「不支持」） |

> 「网关一直在线」在 iOS 上做不到 —— 普通 App 不允许无限期后台运行。
> 这是平台限制，不是移植的缺陷。要常驻只能靠越狱形态（deb）配后台插件。

---

## 许可与来源

本仓库是 [Agent2API](https://github.com/aimod-cc/Agent2API)（AGPL-3.0-only）与
[Agent2Providers](https://github.com/ProvidersPlugin/Agent2Providers)（AGPL-3.0）的
衍生作品，同样以 **AGPL-3.0** 发布，见 [LICENSE](LICENSE)。

它本身**不含**上述两个项目的源码，只含：

- `patches/` —— 对着两个上游的**钉死提交**生成的补丁
- `src/` —— iOS 宿主 crate（C ABI + 日志 + 启动装配）
- `app/` —— Swift 桥与接入说明
- `scripts/` —— 同步上游、改 Xcode 工程、打三种包

「对应源码」（AGPL §1）因此是：上游仓库对应提交 + 本仓库全部内容。
`scripts/sync-upstream.sh` 能把这份组合原样重建出来。

> 把本仓库产出的安装包分发给他人时，请一并提供上述源码（本仓库 + 上游对应提交）。
