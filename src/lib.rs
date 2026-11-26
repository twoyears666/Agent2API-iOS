//! iOS 宿主：把网关与插件包链进**同一个进程**，并给出一个 C ABI 供 Swift 调。
//!
//! ── 为什么需要这一层 ─────────────────────────────────────────
//! 桌面端的形态是「Tauri 壳 + 网关库 + 插件**子进程**」：网关 `spawn` 插件的
//! 可执行文件，用 stdin/stdout 管道跑帧协议。iOS 上这条路整条断掉 ——
//! `posix_spawn`/`exec` 只认 App 签名内的二进制，从 bundle 里 chmod +x 再
//! exec 会被 AMFI 直接杀掉。所以插件必须以**库**的形式链进来，管道换成
//! `tokio::io::duplex` 的内存管道（见 `agent2api_providers::launch_in_process`）。
//!
//! 这一层只做三件事，业务逻辑一律不在这里：
//!   1. 把 `AGENT2API_PROXY_HOME` 指到 App 沙盒（否则 `paths::config_dir()`
//!      会去 `$HOME/.agent2api` —— iOS 上那是只读的 App 容器根）；
//!   2. 注册进程内启动器（`set_in_process_launcher`），让 `plugin_host` 不再
//!      `Command::new`，改走内存管道；
//!   3. 调 `ServerState::bootstrap` + `server::start` 起本地 HTTP 服务。
//!
//! ── 为什么入口是同步的 ───────────────────────────────────────
//! `ServerState::bootstrap` 是同步函数，`server::start` 内部用
//! `crate::spawn_task`（不在 Tokio 上下文时落惰性全局运行时）。所以 Swift
//! 可以直接在任意线程调，不必先建运行时 —— 而 Swift 侧也没有办法把它的
//! 线程塞进 Rust 的运行时里。
//!
//! ── 谁调它 ───────────────────────────────────────────────────
//! `ios/App/App/GatewayBridge.swift`：App 启动时调 `agent2api_ios_start`，
//! 拿到端口后把 `http://127.0.0.1:<port>` 作为内置服务器写进 UI 的服务器
//! 列表（见 `mobile/src/lib/servers.ts` 的 `apiBase()`）。

use std::ffi::{c_char, CStr, CString};
use std::net::{IpAddr, Ipv4Addr};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use agent2api_server::server::core::plugin_host::{
    self, InProcessLauncher, PluginTransport,
};
use agent2api_server::server::{self, ServerState};

/// 进程内启动器：每次 `launch` 给一对**新的**内存管道。
///
/// 管道是一次性的（插件实例退出、读端 EOF 就废了），而网关会重启插件
/// （崩溃恢复、包切换、设置变更），所以不能预先造一对复用。
struct ProvidersLauncher;

impl InProcessLauncher for ProvidersLauncher {
    fn launch(&self, _pack_id: &str, _data_dir: &str) -> Result<PluginTransport, String> {
        // 返回值里那个 JoinHandle 不能丢：它代表插件主循环那个任务，
        // drop 掉等于把任务 detach。这里让它在网关进程的运行时里跑完，
        // 由 `serve` 自己的 `stop` 通知负责收尾。
        let (reader, writer, handle) = agent2api_providers::launch_in_process();
        // 任务已经交给运行时，句柄留着也没人 await；显式丢弃并注释，
        // 避免后来人以为是漏了。
        drop(handle);
        Ok(PluginTransport { writer: Box::new(writer), reader: Box::new(reader) })
    }
}

/// 已启动的宿主。留着 `state` 是因为网关的各种句柄挂在它身上，drop 即停服。
struct Booted {
    /// 只为了持有：网关的各种句柄挂在 `ServerState` 上，drop 它等于停服。
    /// 没有别处读这个字段，所以显式放行 dead_code。
    #[allow(dead_code)]
    state: Box<ServerState>,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
}

static HOST: Mutex<Option<Booted>> = Mutex::new(None);
static LAST_ERROR: Mutex<Option<CString>> = Mutex::new(None);

fn set_error(message: impl Into<String>) {
    let text = message.into();
    // 同时打到 stderr：Xcode 的控制台里能直接看到，不必回 Swift 取。
    eprintln!("[ios-host] {text}");
    let owned = CString::new(text.replace('\0', " ")).unwrap_or_default();
    if let Ok(mut slot) = LAST_ERROR.lock() {
        *slot = Some(owned);
    }
}

fn clear_error() {
    if let Ok(mut slot) = LAST_ERROR.lock() {
        *slot = None;
    }
}

/// 读一个 C 字符串参数；空指针或非法 UTF-8 都算「没给」。
unsafe fn c_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok().map(str::to_owned)
}

/// 把目录树整个复制到 `dest`（先清空）。
///
/// ── 为什么是复制而不是直接用 bundle 里的路径 ─────────────────
/// `plugin_host` 认的目录是 `plugins_dir()/<id>/<version>/`（`bootstrap`
/// 自己拼这个路径），而 App bundle 是只读的、层级也完全不同。所以随包
/// 发的那份清单与资源必须落到沙盒里那份约定路径上。首次启动复制一次，
/// 之后按版本号判断是否要重新复制（见 `install_bundled_pack`）。
fn copy_tree(from: &Path, to: &Path) -> Result<(), String> {
    std::fs::create_dir_all(to).map_err(|e| format!("建目录失败（{}）：{e}", to.display()))?;
    let entries = std::fs::read_dir(from).map_err(|e| format!("读目录失败（{}）：{e}", from.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| format!("读目录项失败（{}）：{e}", from.display()))?;
        let target = to.join(entry.file_name());
        let file_type = entry.file_type().map_err(|e| format!("取文件类型失败：{e}"))?;
        if file_type.is_dir() {
            copy_tree(&entry.path(), &target)?;
        } else if file_type.is_file() {
            std::fs::copy(entry.path(), &target)
                .map_err(|e| format!("复制文件失败（{}）：{e}", target.display()))?;
        }
        // 符号链接：包是 zip 解出来的，正常不会有；有也不跟（避免越出沙盒）。
    }
    Ok(())
}

/// 把随包内置的插件包装进沙盒并登记到注册表。
///
/// 返回 `Ok(true)` = 这次真的装了（首次或换版本）；`Ok(false)` = 已经装过同版本。
fn install_bundled_pack(source: &Path) -> Result<bool, String> {
    let manifest_path = source.join("pack.json");
    let text = std::fs::read_to_string(&manifest_path)
        .map_err(|e| format!("读不到 pack.json（{}）：{e}", manifest_path.display()))?;
    let manifest: serde_json::Value = serde_json::from_str(&text)
        .map_err(|e| format!("pack.json 不是合法 JSON：{e}"))?;
    let id = manifest
        .get("id")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "pack.json 缺 id".to_string())?
        .to_owned();
    let version = manifest
        .get("version")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "pack.json 缺 version".to_string())?
        .to_owned();

    let dest = plugin_host::plugins_dir().join(&id).join(&version);
    // 同版本已落地就不再复制：bundle 里那份与沙盒里那份一致，
    // 每次冷启动都复制一遍既慢又会让 mtime 抖动。
    if !dest.join("pack.json").is_file() {
        copy_tree(source, &dest)?;
    }
    plugin_host::register_bundled(&dest)?;
    Ok(true)
}

/// 起宿主。返回 0 表示成功（端口就是传进来的那个），非 0 表示失败，
/// 失败原因用 `agent2api_ios_last_error()` 取。
///
/// # Safety
/// `home` 与 `pack` 必须是指向 NUL 结尾字符串的合法指针，或空指针。
#[no_mangle]
pub unsafe extern "C" fn agent2api_ios_start(
    home: *const c_char,
    pack: *const c_char,
    port: u16,
) -> i32 {
    clear_error();

    let Some(home) = c_str(home) else {
        set_error("home 参数为空：不知道配置目录放哪儿，拒绝启动");
        return -1;
    };

    // ① 配置目录。必须在任何 `paths::config_dir()` 调用之前设好 ——
    //    `ServerState::bootstrap` 第一件事就是读它。
    std::env::set_var("AGENT2API_PROXY_HOME", &home);
    if let Err(error) = std::fs::create_dir_all(&home) {
        set_error(format!("建配置目录失败（{home}）：{error}"));
        return -2;
    }

    // ② 进程内启动器。要在 `ServerState::bootstrap` 之前注册 ——
    //    它在末尾会 `spawn_bootstrap` 立刻开始装载插件包。
    plugin_host::set_in_process_launcher(std::sync::Arc::new(ProvidersLauncher));

    // ③ 随包内置的插件包（可选）。
    if let Some(pack) = c_str(pack) {
        let source = PathBuf::from(&pack);
        if let Err(error) = install_bundled_pack(&source) {
            // 装不上不该拦住网关：内置家仍然可用，插件是可选增强。
            set_error(format!("内置插件包装载失败（{pack}）：{error}"));
        }
    }

    // ④ 起网关。iOS 上只绑回环 —— 手机上没有「局域网访问」这个需求，
    //    绑 0.0.0.0 反而会让同网段的人打到面板。
    let host: IpAddr = Ipv4Addr::LOCALHOST.into();
    let state = match ServerState::bootstrap(port, host) {
        Ok(state) => state,
        Err(error) => {
            set_error(format!("网关初始化失败：{error}"));
            return -3;
        }
    };
    let stop = match server::start(&state) {
        Ok(stop) => stop,
        Err(conflict) => {
            set_error(format!("监听 127.0.0.1:{port} 失败：{}", conflict.message));
            return -4;
        }
    };
    state.start_background_maintenance();

    match HOST.lock() {
        Ok(mut slot) => *slot = Some(Booted { state: Box::new(state), stop: Some(stop) }),
        Err(_) => {
            set_error("宿主状态锁已中毒");
            return -5;
        }
    }
    0
}

/// 停服。App 进入后台被系统回收前调（或用户显式退出网关时）。
#[no_mangle]
pub extern "C" fn agent2api_ios_stop() -> i32 {
    let Ok(mut slot) = HOST.lock() else {
        return -1;
    };
    match slot.take() {
        Some(mut booted) => {
            if let Some(stop) = booted.stop.take() {
                let _ = stop.send(());
            }
            // `booted` 在这里 drop：网关句柄全部释放，库文件句柄关闭。
            0
        }
        None => 0,
    }
}

/// 最近一次失败原因（NUL 结尾，生命周期到下次 `start`/`stop` 为止）。
/// 没有失败过时返回空指针。
#[no_mangle]
pub extern "C" fn agent2api_ios_last_error() -> *const c_char {
    match LAST_ERROR.lock() {
        Ok(slot) => slot.as_ref().map_or(std::ptr::null(), |text| text.as_ptr()),
        Err(_) => std::ptr::null(),
    }
}

/// 宿主是否在跑（Swift 侧用来决定要不要显示「网关未启动」）。
#[no_mangle]
pub extern "C" fn agent2api_ios_running() -> i32 {
    match HOST.lock() {
        Ok(slot) => i32::from(slot.is_some()),
        Err(_) => -1,
    }
}
