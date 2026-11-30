//! 对比 wasm 后端：cranelift（原生机器码）vs pulley（解释器字节码）。
//!
//! 用法：
//!   cargo run --bin bench --release -- [真实插件.wasm]
//!
//! 测三件事：
//!   1. 编译耗时（`Module::new`）—— 装插件时的等待
//!   2. 实例化耗时（`instantiate_pre` + `instantiate_async`）
//!   3. 执行耗时（CPU 密集的循环与递归）—— 两者真正的速度差
//!
//! 在 macOS 上跑出来的绝对值不能直接搬到 iPad，但**两者的比值**是
//! 同一套 wasmtime 与同一份 LLVM/CRANELIFT 后端，比值基本可移植。

use std::time::Instant;
use wasmtime::{Config, Engine, Instance, Module, Store};

/// CPU 密集的测试模块：`sum` 做 N 次累加，`fib` 做递归。
/// 这两个都不碰内存与系统调用，测的就是「执行 wasm 指令」本身。
const WAT: &str = r#"
(module
  (memory (export "memory") 1)
  (func $sum (export "sum") (param $n i32) (result i64)
    (local $i i32) (local $acc i64)
    (block $done
      (loop $loop
        (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
        (local.set $acc (i64.add (local.get $acc) (i64.extend_i32_s (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $loop)))
    (local.get $acc))
  (func $fib (export "fib") (param $n i32) (result i32)
    (if (result i32) (i32.lt_s (local.get $n) (i32.const 2))
      (then (local.get $n))
      (else
        (i32.add
          (call $fib (i32.sub (local.get $n) (i32.const 1)))
          (call $fib (i32.sub (local.get $n) (i32.const 2)))))))
)
"#;


/// 极简 block_on：wasm 调用在第一次 poll 内同步完成，
/// 不需要真正的反应器（省掉 tokio 依赖）。
fn block_on<F: std::future::Future>(fut: F) -> F::Output {
    use std::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};
    fn noop(_: *const ()) {}
    fn clone(_: *const ()) -> RawWaker { RawWaker::new(std::ptr::null(), &VTABLE) }
    static VTABLE: RawWakerVTable = RawWakerVTable::new(clone, noop, noop, noop);
    let waker = unsafe { Waker::from_raw(RawWaker::new(std::ptr::null(), &VTABLE)) };
    let mut cx = Context::from_waker(&waker);
    let mut fut = std::pin::pin!(fut);
    loop {
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(value) => return value,
            Poll::Pending => std::thread::yield_now(),
        }
    }
}

fn engine(strategy: &str) -> Engine {
    let mut config = Config::new();
    // 与网关 iOS 分支保持一致的配置
    config
        .async_support(true)
        .consume_fuel(true)
        .max_wasm_stack(512 * 1024)
        .memory_reservation(0)
        .memory_guard_size(64 * 1024);
    if strategy == "pulley" {
        // pulley 是**目标三元组**而不是 Strategy：cranelift 照常编译，
        // 但产物是 pulley 字节码，由解释器执行，不需要可执行内存。
        config.target("pulley64-unknown-unknown").expect("pulley 目标不可用");
    }
    Engine::new(&config).expect("引擎创建失败")
}

fn bench(strategy: &str, real_module: Option<&[u8]>) {
    println!("\n══════ {strategy} ══════");

    let t = Instant::now();
    let engine = engine(strategy);
    println!("  引擎创建        {:>10.2} ms", t.elapsed().as_secs_f64() * 1000.0);

    // ① 真实插件模块的编译耗时（装插件时用户等待的就是这一段）
    if let Some(bytes) = real_module {
        let t = Instant::now();
        match Module::new(&engine, bytes) {
            Ok(_) => println!(
                "  真实插件编译    {:>10.2} ms  ({} KiB)",
                t.elapsed().as_secs_f64() * 1000.0,
                bytes.len() / 1024
            ),
            Err(error) => println!("  真实插件编译失败：{error}"),
        }
    }

    // ② 合成模块：编译 + 实例化 + 执行
    let t = Instant::now();
    let module = Module::new(&engine, WAT).expect("合成模块编译失败");
    println!("  合成模块编译    {:>10.2} ms", t.elapsed().as_secs_f64() * 1000.0);

    let mut store = Store::new(&engine, ());
    store.set_fuel(2_000_000_000).expect("设置 fuel 失败");
    let t = Instant::now();
    let instance = block_on(Instance::new_async(&mut store, &module, &[])).expect("实例化失败");
    println!("  实例化          {:>10.2} ms", t.elapsed().as_secs_f64() * 1000.0);

    // ③ 执行：sum 5000 万次累加
    let sum = instance.get_typed_func::<i32, i64>(&mut store, "sum").expect("取 sum 失败");
    let t = Instant::now();
    let value = block_on(sum.call_async(&mut store, 50_000_000)).expect("sum 调用失败");
    let sum_ms = t.elapsed().as_secs_f64() * 1000.0;
    println!("  执行 sum(5e7)   {:>10.2} ms  → {value}", sum_ms);

    // ④ 执行：fib(32) 递归
    let fib = instance.get_typed_func::<i32, i32>(&mut store, "fib").expect("取 fib 失败");
    let t = Instant::now();
    let value = block_on(fib.call_async(&mut store, 32)).expect("fib 调用失败");
    let fib_ms = t.elapsed().as_secs_f64() * 1000.0;
    println!("  执行 fib(32)    {:>10.2} ms  → {value}", fib_ms);

    // ⑤ 单次调用开销（空转 1000 次，看每次的固定成本）
    let t = Instant::now();
    for _ in 0..1000 {
        block_on(sum.call_async(&mut store, 1)).expect("小调用失败");
    }
    println!("  1000 次小调用   {:>10.2} ms", t.elapsed().as_secs_f64() * 1000.0);
}

fn main() {
    let path = std::env::args().nth(1);
    let real = path.as_ref().and_then(|p| std::fs::read(p).ok());
    if let Some(p) = &path {
        println!(
            "真实插件模块：{p}（{}）",
            real.as_ref().map(|b| format!("{} KiB", b.len() / 1024)).unwrap_or_else(|| "读取失败".into())
        );
    }

    bench("cranelift", real.as_deref());
    bench("pulley", real.as_deref());

    println!("\n注：macOS 上的绝对值与 iPad 不同，但两种后端的**比值**可参考。");
}
