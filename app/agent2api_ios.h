/*
 * Agent2API iOS 宿主的 C 接口（对应 ios/src/lib.rs 里那几个 #[no_mangle]）。
 *
 * 由 Swift 侧通过 bridging header 引入；静态库是
 * `target/aarch64-apple-ios/release/libagent2api_ios_host.a`。
 */
#ifndef AGENT2API_IOS_H
#define AGENT2API_IOS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * 起网关。返回 0 表示成功。
 *
 *   home           配置目录（沙盒内可写路径）
 *   log            日志文件路径（建议 Documents 下，方便导出）；NULL = 不写文件
 *   wasm_strategy  wasm 编译后端："pulley"（解释器，无需 JIT）/"cranelift"（JIT）；
 *                  NULL 或空串 = 用默认（cranelift）
 *   port           监听端口（只绑 127.0.0.1）
 *
 * ── 为什么后端要由调用方传 ─────────────────────────────────
 * 同一个二进制会以三种方式安装，编译期区分不出来：
 *   侧载 ipa 没有 JIT 权限（iOS 的 W^X 不允许匿名 PROT_EXEC），只能用解释器；
 *   TrollStore tipa / 越狱 deb 有 dynamic-codesigning，可以走 JIT。
 * 所以由外壳探测一次（mmap(PROT_READ|WRITE|EXEC) 是否成功）再传进来。
 *
 * 失败返回负数，原因用 agent2api_ios_last_error() 取：
 *   -1 home 为空   -2 建配置目录失败   -3 网关初始化失败
 *   -4 端口绑定失败 -5 内部状态异常
 */
int32_t agent2api_ios_start(const char *home, const char *log, const char *wasm_strategy, uint16_t port);

/* 停服。返回 0 表示已停（本来没跑也算 0）。 */
int32_t agent2api_ios_stop(void);

/* 最近一次失败原因；没失败过返回 NULL。指针在下次 start/stop 前有效。 */
const char *agent2api_ios_last_error(void);

/* 1 = 在跑，0 = 没跑，-1 = 内部状态异常。 */
int32_t agent2api_ios_running(void);

#ifdef __cplusplus
}
#endif

#endif /* AGENT2API_IOS_H */
