//! 本机冒烟：在 macOS 上跑一遍 iOS 宿主的**同一条**启动路径。
//!
//! 用法：`cargo run --bin smoke [pulley|cranelift]`
//! 不给参数时用默认后端（cranelift）。
//!
//! 验三件事：
//!   1. 网关能在指定 home 下起来（配置目录重定向生效）；
//!   2. `/health` 有应答；
//!   3. 日志文件真的写进去了（设备上排查全靠它）。

use std::ffi::CString;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

fn get(port: u16, path: &str) -> Result<(u16, String), String> {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).map_err(|e| format!("连不上：{e}"))?;
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .map_err(|e| format!("设超时失败：{e}"))?;
    let request = format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    stream.write_all(request.as_bytes()).map_err(|e| format!("发请求失败：{e}"))?;
    let mut raw = String::new();
    stream.read_to_string(&mut raw).map_err(|e| format!("读响应失败：{e}"))?;
    let status = raw
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|code| code.parse::<u16>().ok())
        .ok_or_else(|| format!("响应没有状态行：{raw:.200}"))?;
    Ok((status, raw))
}

fn main() {
    let strategy = std::env::args().nth(1);
    let port: u16 = 34653;

    let home = std::env::temp_dir().join("agent2api-ios-smoke");
    // 每轮从干净目录起：残留的注册表会让「首次启动」这条路径测不到。
    let _ = std::fs::remove_dir_all(&home);
    let home_c = CString::new(home.to_string_lossy().as_bytes().to_vec()).expect("路径里有 NUL");
    let log_path = home.join("logs").join("gateway.log");
    let log_c = CString::new(log_path.to_string_lossy().as_bytes().to_vec()).expect("路径里有 NUL");
    let strategy_c = strategy
        .as_ref()
        .map(|s| CString::new(s.as_bytes().to_vec()).expect("策略里有 NUL"));

    println!("[smoke] 配置目录 {}", home.display());
    println!("[smoke] wasm 后端 {}", strategy.as_deref().unwrap_or("（默认 cranelift）"));

    let started = Instant::now();
    let code = unsafe {
        agent2api_ios_host::agent2api_ios_start(
            home_c.as_ptr(),
            log_c.as_ptr(),
            strategy_c.as_ref().map_or(std::ptr::null(), |text| text.as_ptr()),
            port,
        )
    };
    if code != 0 {
        let reason = unsafe {
            let ptr = agent2api_ios_host::agent2api_ios_last_error();
            if ptr.is_null() {
                "（没有错误信息）".to_string()
            } else {
                std::ffi::CStr::from_ptr(ptr).to_string_lossy().into_owned()
            }
        };
        eprintln!("[smoke] ❌ 启动失败 code={code}：{reason}");
        std::process::exit(1);
    }
    println!("[smoke] ✅ 启动成功，用时 {:?}", started.elapsed());

    let mut ready = false;
    for _ in 0..50 {
        if get(port, "/health").is_ok() {
            ready = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if !ready {
        eprintln!("[smoke] ❌ 5 秒内 /health 没有应答");
        std::process::exit(1);
    }

    match get(port, "/health") {
        Ok((200, raw)) => {
            let body = raw.split("\r\n\r\n").nth(1).unwrap_or("").trim();
            println!("[smoke] /health → 200 {}", body.chars().take(160).collect::<String>());
        }
        Ok((status, _)) => {
            eprintln!("[smoke] ❌ /health 不是 200，而是 {status}");
            std::process::exit(1);
        }
        Err(error) => {
            eprintln!("[smoke] ❌ {error}");
            std::process::exit(1);
        }
    }

    if agent2api_ios_host::agent2api_ios_running() != 1 {
        eprintln!("[smoke] ❌ running 不是 1");
        std::process::exit(1);
    }

    let stopped = agent2api_ios_host::agent2api_ios_stop();
    println!("[smoke] stop={stopped}");

    match std::fs::metadata(&log_path) {
        Ok(meta) if meta.len() > 0 => println!("[smoke] ✅ 日志 {} 字节：{}", meta.len(), log_path.display()),
        Ok(_) => {
            eprintln!("[smoke] ❌ 日志文件是空的：{}", log_path.display());
            std::process::exit(1);
        }
        Err(error) => {
            eprintln!("[smoke] ❌ 读不到日志文件（{}）：{error}", log_path.display());
            std::process::exit(1);
        }
    }
    println!("[smoke] 全部通过");
}
