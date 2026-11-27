//! 本机冒烟：在 macOS 上跑一遍 iOS 宿主的**同一条**启动路径。
//!
//! iOS 目标编不了的时候（没有 Xcode / iOS SDK），这是唯一能在本机验证
//! 「网关 + 插件包链进同一进程」真的能起来的手段 —— C ABI 那条路径、
//! 配置目录重定向、进程内启动器注册、随包登记，全都走同一份代码。
//!
//! 用法：`cargo run --bin smoke -- [插件包目录]`
//! 不给参数时只起网关，不装插件包。

use std::ffi::CString;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

/// 用裸 TCP 发一个 GET。刻意不引 reqwest：冒烟测试不该再拉一份 HTTP 栈，
/// 而且这里要验的正是「监听端口上到底有没有人应答」。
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
    let pack = std::env::args().nth(1);
    // 端口挑一个高位冷门值，避免和本机在跑的网关（3065）撞车。
    let port: u16 = 34653;

    let home = std::env::temp_dir().join("agent2api-ios-smoke");
    // 每轮从干净目录起：注册表里残留上一轮的包会让「首次安装」这条路径测不到。
    let _ = std::fs::remove_dir_all(&home);
    let home_c = CString::new(home.to_string_lossy().as_bytes().to_vec()).expect("路径里有 NUL");
    // 日志与真机一样走文件：冒烟要验证的正是「设备上拿不到控制台」那条路径，
    // 所以本机也写文件，顺带确认文件通道本身可用。
    let log_path = home.join("logs").join("gateway.log");
    let log_c = CString::new(log_path.to_string_lossy().as_bytes().to_vec()).expect("路径里有 NUL");
    let pack_c = pack.as_ref().map(|dir| {
        let abs = std::fs::canonicalize(dir).unwrap_or_else(|_| dir.into());
        CString::new(abs.to_string_lossy().as_bytes().to_vec()).expect("路径里有 NUL")
    });

    println!("[smoke] 配置目录 {}", home.display());
    println!("[smoke] 插件包 {}", pack.as_deref().unwrap_or("（不装）"));

    let started = Instant::now();
    let code = unsafe {
        agent2api_ios_host::agent2api_ios_start(
            home_c.as_ptr(),
            pack_c.as_ref().map_or(std::ptr::null(), |text| text.as_ptr()),
            log_c.as_ptr(),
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

    // 等监听真正接上：`server::start` 是 bind 之后异步 serve，中间有一小段窗口。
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
        Ok((status, raw)) => {
            let body = raw.split("\r\n\r\n").nth(1).unwrap_or("").trim();
            println!("[smoke] /health → {status} {}", body.chars().take(200).collect::<String>());
            if status != 200 {
                eprintln!("[smoke] ❌ /health 不是 200");
                std::process::exit(1);
            }
        }
        Err(error) => {
            eprintln!("[smoke] ❌ {error}");
            std::process::exit(1);
        }
    }

    // 注册表里应当有刚登记的包（如果有）。
    let registry = home.join("plugins").join("plugins.json");
    if pack.is_some() {
        match std::fs::read_to_string(&registry) {
            Ok(text) => {
                let parsed: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
                let ids: Vec<&str> = parsed["packs"]
                    .as_array()
                    .map(|list| {
                        list.iter()
                            .filter_map(|item| item["id"].as_str())
                            .collect()
                    })
                    .unwrap_or_default();
                println!("[smoke] 注册表里的包：{ids:?}");
                if ids.is_empty() {
                    eprintln!("[smoke] ❌ 注册表是空的，随包登记没生效");
                    std::process::exit(1);
                }
            }
            Err(error) => {
                eprintln!("[smoke] ❌ 读不到注册表（{}）：{error}", registry.display());
                std::process::exit(1);
            }
        }
    }

    let running = agent2api_ios_host::agent2api_ios_running();
    println!("[smoke] running={running}");
    if running != 1 {
        eprintln!("[smoke] ❌ running 不是 1");
        std::process::exit(1);
    }

    // 插件装载是后台任务（`spawn_bootstrap`），给它几秒握手时间；
    // 这里只观察端口还活着，真正的握手断言由 `e2e` 那个 crate 负责。
    std::thread::sleep(Duration::from_secs(3));
    match get(port, "/health") {
        Ok((200, _)) => println!("[smoke] ✅ 3 秒后仍健康"),
        Ok((status, _)) => {
            eprintln!("[smoke] ❌ 3 秒后 /health → {status}");
            std::process::exit(1);
        }
        Err(error) => {
            eprintln!("[smoke] ❌ 3 秒后 {error}");
            std::process::exit(1);
        }
    }

    let stopped = agent2api_ios_host::agent2api_ios_stop();
    println!("[smoke] stop={stopped}");

    // 日志文件必须真的有内容 —— 设备上排查全靠它。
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
