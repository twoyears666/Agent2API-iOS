# 接进 Capacitor 工程

上游的手机端在 `gateway/desktop-tauri/mobile/`，它的 `ios/App/App.xcodeproj` 是标准
Capacitor 工程。这里给出把它改成「网关跑在本进程里」的全部步骤。

前提：已经用 CI 拿到两个产物 —— `agent2api-ios-staticlib`（`.a` + 头文件）与
`agent2api-pack-resources`（`pack.json` + `ui/` + `assets/`）。

---

## 1. 静态库

把 `libagent2api_ios_host.a` 拖进 Xcode 工程（勾选 *Copy items if needed*，加进
App target）。然后在 **Build Settings → Other Linker Flags** 追加：

```
-lz -lc++
```

Rust 静态库依赖 `libc++`（`rusqlite` 的 bundled SQLite 与 `ring` 的汇编部分都要它），
Capacitor 工程默认只链了 `libz`。

> 如果链接期报一堆 `___chkstk_darwin` / `_objc_msgSend` 未定义，通常是漏了
> `-lc++` 或工程里没有 `SystemConfiguration.framework`（`reqwest` 的系统代理探测要用）。

## 2. 头文件

新建 `App/App-Bridging-Header.h`（或复用已有的），写入：

```objc
#import "agent2api_ios.h"
```

在 **Build Settings → Objective-C Bridging Header** 指向它。

## 3. Swift 文件

把本目录的 `GatewayBridge.swift` 与 `GatewayViewController.swift` 拖进 App target。

## 4. Storyboard

打开 `Base.lproj/Main.storyboard`，选中那个 `CAPBridgeViewController`，
把 **Custom Class** 从 `CAPBridgeViewController` 改成 `GatewayViewController`
（Module 留空或选 App）。

`GatewayViewController` 会在 `super.viewDidLoad()` **之前**同步把网关拉起来，
之后才让 Capacitor 创建 WebView —— 这样界面第一帧就能 `fetch` 到网关。

## 5. 插件包资源

把 CI 产出的 `pack/` 整个目录拖进工程（勾选 *Create folder references*，
**不要**选 *Create groups* —— 需要保留目录结构）。确认它在
**Build Phases → Copy Bundle Resources** 里。

`GatewayViewController` 用 `Bundle.main.path(forResource: "pack", ofType: nil)` 找它，
`GatewayBridge` 会把它复制进沙盒再登记（bundle 是只读的，而网关认的是
`Application Support/Agent2API/plugins/<id>/<version>/`）。

## 6. Web 产物

```bash
cd gateway/desktop-tauri/mobile
npm install
npm run build:ios        # = vite build --mode apk + cap sync ios
```

`build:ios` 里的 `cap sync ios` 会把 `android-www/` 拷进 `ios/App/App/public/`。

> 名字叫 `android-www` 是上游的历史包袱（两个平台共用一份产物），别改。

## 7. ATS

`Info.plist` 里已经有 `NSAllowsArbitraryLoads` 与 `NSAllowsLocalNetworking`（上游为了
连局域网网关加的）。**本机网关走 `127.0.0.1`，属于 localhost，本来就不受 ATS 限制** ——
这两项留着是为了「用户还可以连局域网里的另一台网关」这个场景，不是本机网关需要的。

---

## 已知的行为差异

| 场景 | 桌面端 | iOS |
| --- | --- | --- |
| 网关生命周期 | 随 App 常驻 | 随 App 前台/后台切换被挂起，恢复后继续 |
| 插件 | 子进程，崩溃只死一个进程 | 同进程，靠 `tokio::spawn` + 看门狗隔离 |
| 局域网访问 | 可开 `0.0.0.0` | 只绑 `127.0.0.1`（手机上没有这个需求，且更安全） |
| 软件更新 | 自己下载安装包 | 只能跳 App Store / TestFlight |
| 外部子进程 | `kiro` CLI、`qoder` UMID 组件 | 不可用（已 `cfg` 掉，返回明确的「不支持」） |

---

## 排查

| 现象 | 原因 |
| --- | --- |
| 界面显示「配置服务器」页 | 网关没起来。看 Xcode 控制台的 `[Gateway] 启动失败：…` |
| `[Gateway] 启动失败：…` 里提到 `端口` | 34653–34657 都被占（极少见）；改 `GatewayBridge.ports` |
| 满屏「无法连接网关」 | WebView 里没有 `__A2A_LOCAL_GATEWAY__`。确认 Storyboard 的 Custom Class 改了 |
| 提供商列表是空的 | 插件包没进 bundle，或 `pack.json` 里没有当前平台的 `entry`（进程内形态不需要真的存在这个文件，但清单必须有这个键） |
| 链接期 `_sqlite3_…` 未定义 | 漏了 `-lz`（bundled SQLite 需要 zlib） |
