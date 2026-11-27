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
//! ── 为什么日志是一等公民 ─────────────────────────────────────
//! 设备上没有 Xcode 控制台，`eprintln!` 写进虚无。而「Rust 没起来」这件事
//! 恰恰发生在最早期（配置目录、开库、绑定端口、插件装载），任何一个环节
//! 失败都只表现为界面上一句「网关没有启动」。所以这里把日志通道建在
//! **做任何别的事之前**：
//!   · 宿主自己的每一步（参数、阶段、耗时、错误码）写 `[ios-host]`；
//!   · 网关自己的 `console_line` 通过 `AGENT2API_LOG_FILE` 落到同一个文件；
//!   · panic 也进同一个文件（iOS 上 release 是 panic=abort，没 hook 的话
//!     进程直接没了，什么都不留）。
//!
//! ── 为什么入口是同步的 ───────────────────────────────────────
//! `ServerState::bootstrap` 是同步函数，`server::start` 内部用
//! `crate::spawn_task`（不在 Tokio 上下文时落惰性全局运行时）。所以 Swift
//! 可以直接在任意线程调，不必先建运行时 —— 而 Swift 侧也没有办法把它的
//! 线程塞进 Rust 的运行时里。
//!
//! ── 谁调它 ───────────────────────────────────────────────────
//! `ios/App/App/GatewayBridge.swift`：App 启动时调 `agent2api_ios_start`，
//! 拿到端口后把 `http://127.0.0.1:<port>` 作为内置服务器注入 WebView
//! （见 `mobile/src/lib/servers.ts` 的 `builtinServer()`）。

use std::ffi::{c_char, CStr, CString};
use std::io::Write;
use std::net::{IpAddr, Ipv4Addr};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

use agent2api_server::server::core::plugin_host::{
    self, InProcessLauncher, PluginTransport,
};
use agent2api_server::server::{self, logging, ServerState};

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
/// 日志文件路径（Swift 传进来的 Documents 内路径）。
static LOG_PATH: Mutex<Option<PathBuf>> = Mutex::new(None);

/// 单个日志文件的上限：超了就在启动时滚一份 `.1`。
///
/// 为什么要滚：设备上的日志只能靠「导出 Documents」拿出来，而
/// `logs/server.log` 会随运行时间无限长 —— 用户回传时几百 MB 既传不动
/// 也没人看得完。滚动只保留最近两代，够定位一次启动失败。
const MAX_LOG_BYTES: u64 = 4 * 1024 * 1024;

/// 宿主自己的日志行：控制台 + 文件各一份。
///
/// 不加锁、失败即忽略 —— 日志写不进去绝不能反过来把启动流程搞挂。
fn host_log(message: &str) {
    eprintln!("[ios-host] {message}");
    let Ok(slot) = LOG_PATH.lock() else { return };
    let Some(path) = slot.as_ref() else { return };
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(file, "[ios-host] {message}");
    }
}

/// panic 也要落到日志里。
///
/// release 档是 `panic = "abort"`：没有 hook 时进程直接消失，设备上什么
/// 都不留 —— 「点开就闪退」正是最难查的那种。装了 hook 至少能留下
/// 「哪个函数、哪一行 panic 的」。
fn install_panic_hook() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            host_log(&format!("panic: {info}"));
            previous(info);
        }));
    });
}

fn rotate_if_large(path: &Path) {
    match std::fs::metadata(path) {
        Ok(meta) if meta.len() > MAX_LOG_BYTES => {
            let backup = path.with_extension("1.log");
            let _ = std::fs::remove_file(&backup);
            let _ = std::fs::rename(path, &backup);
        }
        _ => {}
    }
}

fn set_error(message: impl Into<String>) {
    let text = message.into();
    // 同时打到 stderr 与日志文件：设备上只能靠文件那份。
    host_log(&format!("❌ {text}"));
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
        host_log(&format!("复制内置插件包 {} → {}", source.display(), dest.display()));
        copy_tree(source, &dest)?;
    } else {
        host_log(&format!("内置插件包已就位：{}", dest.display()));
    }
    plugin_host::register_bundled(&dest)?;
    host_log(&format!("插件包已登记：{id} v{version}"));
    Ok(true)
}

/// 起宿主。返回 0 表示成功（端口就是传进来的那个），非 0 表示失败，
/// 失败原因用 `agent2api_ios_last_error()` 取。
///
/// 错误码（写进日志，界面只显示文案）：
///   -1  home 参数为空
///   -2  建配置目录失败
///   -3  网关初始化失败（开库 / 读配置 / 迁移）
///   -4  端口绑定失败（候选端口全占）
///   -5  宿主状态锁中毒
///
/// # Safety
/// `home` / `pack` / `log` 必须是指向 NUL 结尾字符串的合法指针，或空指针。
#[no_mangle]
pub unsafe extern "C" fn agent2api_ios_start(
    home: *const c_char,
    pack: *const c_char,
    log: *const c_char,
    port: u16,
) -> i32 {
    clear_error();

    // ── ⓪ 先把日志通道建起来 ────────────────────────────────────
    // 必须排在所有别的动作之前：后面任何一步失败，都要能在设备上留下痕迹。
    if let Some(path) = c_str(log) {
        let path = PathBuf::from(path);
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        rotate_if_large(&path);
        if let Ok(mut slot) = LOG_PATH.lock() {
            *slot = Some(path.clone());
        }
        // 网关自己的 `console_line` 认这个变量（见 logging::log_file_path）。
        std::env::set_var("AGENT2API_LOG_FILE", &path);
    }
    install_panic_hook();
    host_log(&format!(
        "── 启动 ── port={port} home={:?} pack={:?} log={:?}",
        c_str(home),
        c_str(pack),
        c_str(log)
    ));
    let started = Instant::now();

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
    host_log(&format!("配置目录 {home}"));

    // ② 网关的文件日志通道。装好之后 `logging::log` 的每一行都会落到
    //    同一个文件里 —— 这是排查「插件为什么没加载」唯一的信息源。
    logging::init_file_sink();

    // ③ 进程内启动器。要在 `ServerState::bootstrap` 之前注册 ——
    //    它在末尾会 `spawn_bootstrap` 立刻开始装载插件包。
    plugin_host::set_in_process_launcher(std::sync::Arc::new(ProvidersLauncher));
    host_log("进程内启动器已注册（不再 spawn 子进程）");

    // ④ 随包内置的插件包（可选）。
    if let Some(pack) = c_str(pack) {
        let source = PathBuf::from(&pack);
        if let Err(error) = install_bundled_pack(&source) {
            // 装不上不该拦住网关：内置家仍然可用，插件是可选增强。
            set_error(format!("内置插件包装载失败（{pack}）：{error}"));
        }
    } else {
        host_log("没有内置插件包（pack 参数为空）");
    }

    // ⑤ 起网关。iOS 上只绑回环 —— 手机上没有「局域网访问」这个需求，
    //    绑 0.0.0.0 反而会让同网段的人打到面板。
    let host: IpAddr = Ipv4Addr::LOCALHOST.into();
    let bootstrap_started = Instant::now();
    let state = match ServerState::bootstrap(port, host) {
        Ok(state) => state,
        Err(error) => {
            set_error(format!("网关初始化失败：{error}"));
            return -3;
        }
    };
    host_log(&format!("网关初始化完成，用时 {:?}", bootstrap_started.elapsed()));

    let listen_started = Instant::now();
    let stop = match server::start(&state) {
        Ok(stop) => stop,
        Err(conflict) => {
            set_error(format!("监听 127.0.0.1:{port} 失败：{}", conflict.message));
            return -4;
        }
    };
    host_log(&format!("监听已建立，用时 {:?}", listen_started.elapsed()));
    state.start_background_maintenance();

    match HOST.lock() {
        Ok(mut slot) => *slot = Some(Booted { state: Box::new(state), stop: Some(stop) }),
        Err(_) => {
            set_error("宿主状态锁已中毒");
            return -5;
        }
    }
    host_log(&format!("✅ 启动完成，总用时 {:?}，地址 http://127.0.0.1:{port}", started.elapsed()));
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
            host_log("收到停止请求");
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
