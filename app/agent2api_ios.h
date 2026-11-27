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
 *   home  配置目录（沙盒内的可写路径，例如 Library/Application Support/Agent2API）
 *   pack  随包内置的插件包目录（含 pack.json）；传 NULL 表示不装
 *   log   日志文件路径（建议放 Documents 下，方便用「文件」App 导出）；
 *         传 NULL 表示不写文件（设备上等于没有任何日志，只建议在本机调试时用）
 *   port  监听端口（只绑 127.0.0.1）
 *
 * 失败时返回负数，原因用 agent2api_ios_last_error() 取：
 *   -1 home 为空   -2 建配置目录失败   -3 网关初始化失败
 *   -4 端口绑定失败 -5 内部状态异常
 *
 * 同步阻塞：首次启动会开库、读配置、登记插件包，通常 1~3 秒。
 * 日志文件在启动最开始就会被打开，因此**连 -1 之前的失败都有记录**；
 * 网关自身的运行日志（`[Server]` / `[Plugin]` 等）也会写进同一个文件。
 */
int32_t agent2api_ios_start(const char *home, const char *pack, const char *log, uint16_t port);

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
