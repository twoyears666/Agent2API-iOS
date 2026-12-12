//! iOS 宿主：把 Agent2API 网关链进 App 进程，并给出一个 C ABI 供 Swift 调。
//!
//! ── 与 0.1.0（基于网关 3.4.2）的区别 ───────────────────────
//! 3.4.2 的插件是「按平台编一份可执行文件、网关 spawn 它、用 stdin/stdout
//! 跑帧协议」。iOS 禁止 spawn 未签名二进制，所以那一版要把插件包**当库**
//! 链进来，再用 `tokio::io::duplex` 冒充管道，并为此在上游加了
//! `Transport::Duplex` / `InProcessLauncher` 一整套抽象。
//!
//! 3.6 的插件体系改成 wasm 优先：包是 `wasm32-unknown-unknown`，与平台无关，
//! 上游也把 `InProcessLauncher` 整个删掉了。于是 iOS 这边**不需要**再链接
//! 任何插件代码 —— 只需要把网关跑起来，插件由 wasm 运行时加载。
//!
//! ── 唯一需要 iOS 特判的地方：wasm 编译后端 ─────────────────
//! wasmtime 默认用 cranelift，它会把 wasm 编译成机器码、写进需要 `PROT_EXEC`
//! 的内存。iOS 的 W^X 只允许签名过的可执行页，普通 App 拿不到 ——
//! 侧载 ipa 上这条路会被内核拒掉。所以：
//!   · 侧载 ipa（无 JIT）→ `pulley64` 解释器，纯解释执行，不生成机器码；
//!   · TrollStore tipa / 越狱 deb（有 `dynamic-codesigning`）→ cranelift，原生速度。
//! 由外壳探测一次（`mmap(PROT_READ|WRITE|EXEC)` 是否成功）并作为参数传进来，
//! 本 crate 只负责写进 `AGENT2API_WASM_STRATEGY`。
//!
//! ── 日志 ───────────────────────────────────────────────────
//! 设备上没有控制台，`eprintln!` 与 `NSLog` 都进虚无，而「网关没起来」只表现
//! 为界面上一句话。所以日志通道建在**做任何事之前**：宿主自己写 `[ios-host]`，
//! 网关自身经 `AGENT2API_LOG_FILE` 写进同一个文件，panic 也进同一个文件
//! （release 是 panic=abort，没 hook 就什么都不留）。

use std::ffi::{c_char, CStr, CString};
use std::io::Write;
use std::net::{IpAddr, Ipv4Addr};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

use agent2api_server::server::{self, logging, ServerState};

/// 给**当前线程**装一条备用信号栈。
///
/// ── 为什么必须逐线程装 ────────────────────────────────────────
/// `sigaltstack` 是**线程属性**，不是进程属性。外壳（`GatewayBridge.swift`
/// 的 `installCrashHandler`）只在启动线程上装过一次，而 tokio 的 worker 是
/// 运行时自己起的，拿不到那条备用栈 —— 于是崩在 worker 上时 `SA_ONSTACK`
/// 形同虚设：处理器跑在已经耗尽的栈上二次 fault，系统只能直接收场，
/// 日志里连 `[crash]` 都不会出现。这正是「日志戛然而止」的形态之一。
///
/// `sigaction` 本身是进程级的，所以处理器早就装好了；缺的只是这条栈。
fn install_thread_alt_stack() {
    // 64 KiB 够跑一个只做 `write(2)` 的处理器。用 `Box::leak` 让它活到进程
    // 结束：内核会一直握着这个指针，提前释放等于给信号处理器埋雷。
    const SIZE: usize = 64 * 1024;
    let stack = Box::leak(vec![0u8; SIZE].into_boxed_slice());
    let description = libc::stack_t {
        ss_sp: stack.as_mut_ptr().cast(),
        ss_size: SIZE,
        ss_flags: 0,
    };
    // SAFETY: stack 已 leak，指针在进程剩余生命周期内始终有效。
    unsafe {
        libc::sigaltstack(&description, std::ptr::null_mut());
    }
}

/// 已启动的宿主。留着 `state` 是因为网关的各种句柄挂在它身上，drop 即停服。
struct Booted {
    #[allow(dead_code)]
    state: Box<ServerState>,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
    /// 网关的后台任务跑在这个运行时上，必须与宿主同寿。
    /// 3.6 的 `server::start` 内部会直接调 `tokio::task::spawn_blocking`
    /// （见 server/shutdown.rs 的启动装配段），不在运行时上下文里就 panic。
    #[allow(dead_code)]
    runtime: tokio::runtime::Runtime,
}

static HOST: Mutex<Option<Booted>> = Mutex::new(None);
static LAST_ERROR: Mutex<Option<CString>> = Mutex::new(None);
static LOG_PATH: Mutex<Option<PathBuf>> = Mutex::new(None);

/// 单个日志文件的上限：超了就在启动时滚一份 `.1`。
/// 设备上导出几百 MB 的日志既传不动也没人看得完，留两代足够定位一次启动失败。
const MAX_LOG_BYTES: u64 = 4 * 1024 * 1024;

fn host_log(message: &str) {
    eprintln!("[ios-host] {message}");
    let Ok(slot) = LOG_PATH.lock() else { return };
    let Some(path) = slot.as_ref() else { return };
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(file, "[ios-host] {message}");
    }
}

/// panic 也要落到日志里（release 是 panic=abort，没 hook 进程直接消失）。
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
    if let Ok(meta) = std::fs::metadata(path) {
        if meta.len() > MAX_LOG_BYTES {
            let backup = path.with_extension("1.log");
            let _ = std::fs::remove_file(&backup);
            let _ = std::fs::rename(path, &backup);
        }
    }
}

fn set_error(message: impl Into<String>) {
    let text = message.into();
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

unsafe fn c_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok().map(str::to_owned)
}

/// 起宿主。返回 0 表示成功。
///
/// 错误码（写进日志，界面只显示文案）：
///   -1  home 为空   -2  建配置目录失败   -3  网关初始化失败
///   -4  端口绑定失败   -5  内部状态异常
///
/// # Safety
/// 三个 `*const c_char` 必须是指向 NUL 结尾字符串的合法指针，或空指针。
#[no_mangle]
pub unsafe extern "C" fn agent2api_ios_start(
    home: *const c_char,
    log: *const c_char,
    wasm_strategy: *const c_char,
    port: u16,
) -> i32 {
    clear_error();

    // ── ⓪ 日志通道先建起来 ────────────────────────────────────
    if let Some(path) = c_str(log) {
        let path = PathBuf::from(path);
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        rotate_if_large(&path);
        if let Ok(mut slot) = LOG_PATH.lock() {
            *slot = Some(path.clone());
        }
        std::env::set_var("AGENT2API_LOG_FILE", &path);
    }
    install_panic_hook();

    let strategy = c_str(wasm_strategy);
    host_log(&format!(
        "── 启动 ── port={port} home={:?} wasm={:?}",
        c_str(home),
        strategy
    ));
    let started = Instant::now();

    let Some(home) = c_str(home) else {
        set_error("home 参数为空：不知道配置目录放哪儿，拒绝启动");
        return -1;
    };
    std::env::set_var("AGENT2API_PROXY_HOME", &home);
    if let Err(error) = std::fs::create_dir_all(&home) {
        set_error(format!("建配置目录失败（{home}）：{error}"));
        return -2;
    }

    // ── wasm 后端 ──────────────────────────────────────────────
    // 空串 / 空指针 = 不指定，走 wasmtime 默认（cranelift）。
    if let Some(strategy) = strategy.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        std::env::set_var("AGENT2API_WASM_STRATEGY", strategy);
        host_log(&format!("wasm 后端指定为 {strategy}"));
    } else {
        host_log("wasm 后端未指定，用默认（cranelift / JIT）");
    }

    // 网关自己的运行日志落到同一个文件
    logging::init_file_sink();

    let host: IpAddr = Ipv4Addr::LOCALHOST.into();

    // ── 必须在 Tokio 运行时上下文里启动 ────────────────────────
    // 3.6 的 `server::start` 会直接调 `tokio::task::spawn_blocking`
    // （server/shutdown.rs 的启动装配段），不在运行时上下文里就 panic。
    // 3.4.2 时代没这个问题 —— 那时它只走 `crate::spawn_task`，那个函数
    // 自带「没有运行时就用全局运行时」的兜底。
    // ── worker 线程栈：默认 2 MiB 不够 ─────────────────────────
    // 插件加载链路是深异步调用（bootstrap → load_capabilities → control →
    // call → call_with_cancel → ensure → call_wasm → invoke_inner），
    // 每层 async 状态机都在栈上占一份。2 MiB 下会栈溢出。
    //
    // 而栈溢出在 iOS 上的表现极其隐蔽：SIGSEGV 处理器**必须**跑在另一条
    // 栈上（sigaltstack），但 sigaltstack 是**每个线程独立**的 —— 我们只
    // 在启动线程装过，Tokio worker 没有。于是处理器在耗尽的栈上二次 fault，
    // 系统直接 SIGKILL：进程消失、日志戛然而止、连 [crash] 行都没有。
    // 这正是排查了十几轮才定位到的形态。
    //
    // 抬到 16 MiB：pulley 解释器把 wasm 栈上限设成 4 MiB，wasmtime 的
    // async fiber 又要 8 MiB，宿主侧的 async 帧还要叠在上面。8 MiB 时
    // 余量只剩薄薄一层，调用链再深一点就又会踩线。栈是 mmap 出来的、
    // 按需提交，调大只花地址空间，不占物理内存。
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .thread_stack_size(32 * 1024 * 1024)
        .on_thread_start(install_thread_alt_stack)
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            set_error(format!("建 Tokio 运行时失败：{error}"));
            return -3;
        }
    };

    let boot_started = Instant::now();
    let (state, stop) = {
        // 进入运行时上下文：bootstrap 里的预热与 start 里的 spawn_blocking
        // 都要它。guard 在块结束时释放，之后 runtime 才能移进 Booted。
        let _guard = runtime.enter();

        let mut state = match ServerState::bootstrap(port, host) {
            Ok(state) => state,
            Err(error) => {
                set_error(format!("网关初始化失败：{error}"));
                return -3;
            }
        };
        // 面板跑在本机：与桌面壳同口径。它决定「人机验证读哪一套配置」——
        // 桌面端那份默认是关的，于是 iOS 上登录页不会强求验证码。
        state.local_panel = true;
        host_log(&format!("网关初始化完成，用时 {:?}", boot_started.elapsed()));

        let listen_started = Instant::now();
        let stop = match server::start(&state) {
            Ok(stop) => stop,
            Err(conflict) => {
                set_error(format!("监听 127.0.0.1:{port} 失败：{}", conflict.message));
                return -4;
            }
        };
        host_log(&format!("监听已建立，用时 {:?}", listen_started.elapsed()));
        (state, stop)
    };

    match HOST.lock() {
        Ok(mut slot) => *slot = Some(Booted { state: Box::new(state), stop: Some(stop), runtime }),
        Err(_) => {
            set_error("宿主状态锁已中毒");
            return -5;
        }
    }
    host_log(&format!(
        "✅ 启动完成，总用时 {:?}，地址 http://127.0.0.1:{port}",
        started.elapsed()
    ));
    0
}

/// 停服。
#[no_mangle]
pub extern "C" fn agent2api_ios_stop() -> i32 {
    let Ok(mut slot) = HOST.lock() else { return -1 };
    match slot.take() {
        Some(mut booted) => {
            host_log("收到停止请求");
            if let Some(stop) = booted.stop.take() {
                let _ = stop.send(());
            }
            0
        }
        None => 0,
    }
}

/// 最近一次失败原因；没失败过返回空指针。
#[no_mangle]
pub extern "C" fn agent2api_ios_last_error() -> *const c_char {
    match LAST_ERROR.lock() {
        Ok(slot) => slot.as_ref().map_or(std::ptr::null(), |text| text.as_ptr()),
        Err(_) => std::ptr::null(),
    }
}

/// 1 = 在跑，0 = 没跑，-1 = 内部状态异常。
#[no_mangle]
pub extern "C" fn agent2api_ios_running() -> i32 {
    match HOST.lock() {
        Ok(slot) => i32::from(slot.is_some()),
        Err(_) => -1,
    }
}
