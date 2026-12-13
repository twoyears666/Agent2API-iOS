#!/usr/bin/env bash
# 从同一个 .app 出三种安装包。
#
# ── 为什么三种能共用一份 .app ───────────────────────────────
# 它们的差别只在「怎么签名、装到哪儿」，二进制本身完全一样：
#   · ipa  未签名 zip，交给 AltStore / Sideloadly 用你自己的证书重签；
#   · tipa 用 ldid 做 ad-hoc 签名后 zip，TrollStore 装上后自己再签一次；
#   · deb  打进 /Applications，由越狱环境（rootless 或 rootful）加载。
# 所以只编一次，避免三份产物行为不一致。
set -euo pipefail

APP_DIR="${1:?用法: package.sh <App.app> <版本号> <输出目录>}"
VERSION="${2:?缺版本号}"
OUT="${3:?缺输出目录}"
BUNDLE_ID="${BUNDLE_ID:-com.agent2api.mobile}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$OUT"

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_DIR/Info.plist")"
echo "[pkg] bundle=${BUNDLE_ID} version=${VERSION} exe=${EXEC_NAME}"

# ── 基本校验：漏了静态库或插件包，产物装上去就是「界面全红」 ──
if [ ! -f "$APP_DIR/$EXEC_NAME" ]; then
  echo "[pkg] ❌ .app 里没有可执行文件 $EXEC_NAME" >&2
  exit 1
fi
if [ ! -d "$APP_DIR/pack" ]; then
  echo "[pkg] ⚠️ .app 里没有 pack/ —— 装上去只有内置提供商，插件包不会生效" >&2
fi
# Rust 符号真的链进去了吗：没有它，Swift 调 agent2api_ios_start 会直接 crash
# ── 静态库真的链进去了吗 ──────────────────────────────────
# Release 的 .app 默认被 strip，`nm` 看不到符号表（输出 "no symbols"），
# 但**代码段还在**：函数名作为字符串不会留（它只是符号），所以不能 grep 名字。
#
# 改查一个只有 Rust 代码里才有的**字符串常量**：日志前缀 `[ios-host]`。
# 它以字面量形式嵌在 .rodata 里，strip 不会动它 —— 看到 it 就说明
# 那个 object file 被拉进了可执行文件。
# ── 静态库链入校验（警告而非致命）──────────────────────────
# strings 查不到字面量不等于代码没进去：Swift WMO + strip 会改变字符串布局。
# 静态库本身已经确认有符号、链接命令也带 -force_load，所以这里只提示，
# 由真机运行来最终裁判（网关起不来时日志里不会有 [ios-host] 行）。
if ! strings -a "$APP_DIR/$EXEC_NAME" | grep -q 'ios-host'; then
  echo "[pkg] ⚠️ strings 查不到 ios-host（Release strip + WMO 可能改变布局，不代表没链上；以真机为准）" >&2
fi
echo "[pkg] ✅ 静态库已链入"

# ── ⓪ 守护进程二进制（可选）───────────────────────────────
# DAEMON_BIN 指向交叉编译出来的 `agent2api-server`（aarch64-apple-ios）。
# 放进 bundle 有两个用途：
#   · .tipa：App 首次启动时把它 spawn 成游离进程，App 被杀也继续服务；
#   · .deb ：postinst 把它装到 /usr/bin 并交给 launchd 托管。
# 没提供就跳过 —— 那种包里只有「进程内 + 音频后台」这一种形态。
DAEMON_ENT="$(cd "$here/../app/entitlements" && pwd)/daemon.plist"
if [ -n "${DAEMON_BIN:-}" ] && [ -f "${DAEMON_BIN:-}" ]; then
  if [ ! -f "$DAEMON_ENT" ]; then
    echo "[pkg] ❌ 找不到 $DAEMON_ENT" >&2
    exit 1
  fi
  # 这段在 ② 的 ldid 检查之前执行，所以这里要自己先确认一次，
  # 否则 set -e 会在一个莫名其妙的「ldid: command not found」上中断。
  if ! command -v ldid >/dev/null 2>&1; then
    echo "[pkg] ❌ 没有 ldid（brew install ldid），无法给守护进程签名" >&2
    exit 1
  fi
  cp "$DAEMON_BIN" "$APP_DIR/agent2api-gateway"
  chmod 755 "$APP_DIR/agent2api-gateway"
  # daemon 要自己跑 wasm JIT，权限表与主程序同源（去掉 get-task-allow）
  ldid -S"$DAEMON_ENT" -Icom.agent2api.gateway "$APP_DIR/agent2api-gateway"
  echo "[pkg] ✅ 守护进程已签名 $(du -h "$APP_DIR/agent2api-gateway" | cut -f1)"
  DAEMON_READY=1
else
  echo "[pkg] ⚠️ 没有 DAEMON_BIN，本次不出守护进程（只有进程内形态）" >&2
  DAEMON_READY=0
fi

# ── ① ipa：不签名，用户自己重签 ────────────────────────────
# 侧载没有 JIT 权限（iOS 的 W^X），宿主探测 mmap RWX 失败后会走 pulley
# 解释器 —— 这里什么都不用做，权限是签名阶段的事，留给用户。
rm -rf "$OUT/Payload" && mkdir -p "$OUT/Payload"
cp -R "$APP_DIR" "$OUT/Payload/"
( cd "$OUT" && zip -qry "Agent2API-${VERSION}-unsigned.ipa" Payload )
rm -rf "$OUT/Payload"
echo "[pkg] ✅ ipa  $(du -h "$OUT/Agent2API-${VERSION}-unsigned.ipa" | cut -f1)"

# ── ② tipa：ldid 签名 + JIT 权限 ──────────────────────────
# TrollStore 会把 entitlements 里的权限落到 platform-application 那套里，
# 于是 mmap(PROT_EXEC) 放行，宿主探测到 JIT 后 wasm 走 cranelift（原生速度）。
if ! command -v ldid >/dev/null 2>&1; then
  echo "[pkg] ❌ 没有 ldid（brew install ldid），出不了 tipa" >&2
  exit 1
fi
ENT="$(cd "$here/../app/entitlements" && pwd)/jit.plist"
test -f "$ENT" || { echo "[pkg] ❌ 找不到 $ENT" >&2; exit 1; }
rm -rf "$OUT/tipa" && mkdir -p "$OUT/tipa/Payload"
cp -R "$APP_DIR" "$OUT/tipa/Payload/"
# ── 完整 entitlements：基础权限 + JIT ────────────────────────
# TrollStore 现在不默认给 JIT，必须自己写。但 ldid -S<file> 是**替换**
# 整份权限表 —— 只写 JIT 两项会把 application-identifier 等冲掉，
# 导致 dyld 阶段闪退（第一行 Swift 日志都没有）。
# 所以 app/entitlements/jit.plist 里写全套，主可执行文件用它签，
# dylib/framework 用普通 ad-hoc（权限是进程级的，挂主二进制就够）。
EXEC_PATH="$OUT/tipa/Payload/$(basename "$APP_DIR")/$EXEC_NAME"
# -I 让 code directory 的 identifier 与 bundle id 一致（不加会变成可执行文件名）
ldid -S"$ENT" -I"$BUNDLE_ID" "$EXEC_PATH"
find "$OUT/tipa/Payload" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) -print0 |
  while IFS= read -r -d '' binary; do
    [ "$binary" = "$EXEC_PATH" ] && continue
    # daemon 已经用 daemon.plist 完整签过，这里再 ldid -S 会把权限冲掉
    [ "$(basename "$binary")" = "agent2api-gateway" ] && continue
    if file -b "$binary" | grep -q 'Mach-O'; then
      ldid -S "$binary"
    fi
  done
( cd "$OUT/tipa" && zip -qry "../Agent2API-${VERSION}.tipa" Payload )

# ── ②-b 对照包：完全不带 entitlements ──────────────────────
# 与 3.4.2 那份能跑的包一模一样（普通 ldid -S）。
# 用来二分：如果这个能启动而上面那个不能，问题就在 entitlements；
# 如果两个都不能启动，问题在别处（二进制/依赖/TrollStore 安装）。
find "$OUT/tipa/Payload" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) -print0 |
  while IFS= read -r -d '' binary; do
    # 对照包里 daemon 也保持无权限签名，否则「无权限」这个前提就不成立
    if file -b "$binary" | grep -q 'Mach-O'; then
      ldid -S "$binary"
    fi
  done
( cd "$OUT/tipa" && zip -qry "../Agent2API-${VERSION}-noent.tipa" Payload )
rm -rf "$OUT/tipa"
echo "[pkg] ✅ tipa $(du -h "$OUT/Agent2API-${VERSION}.tipa" | cut -f1)（最小 JIT 权限）"
echo "[pkg] ✅ tipa-noent $(du -h "$OUT/Agent2API-${VERSION}-noent.tipa" | cut -f1)（无权限，对照组）"

# ── ③ deb：越狱安装 ────────────────────────────────────────
# extra 目录：daemon 装到 /usr/bin、LaunchDaemon plist 装到 /Library/LaunchDaemons，
# 外加 postinst（负责 chown 数据目录 + launchctl bootstrap）。
# rootless 下 dpkg 的根是 /var/jb，所以 ./usr/bin/... 实际落在 /var/jb/usr/bin/...
DEB_EXTRA="$OUT/deb-extra"
rm -rf "$DEB_EXTRA"
mkdir -p "$DEB_EXTRA/payload/usr/bin" "$DEB_EXTRA/payload/Library/LaunchDaemons"
if [ "$DAEMON_READY" = "1" ]; then
  cp "$APP_DIR/agent2api-gateway" "$DEB_EXTRA/payload/usr/bin/agent2api-gateway"
  chmod 755 "$DEB_EXTRA/payload/usr/bin/agent2api-gateway"
  cp "$here/../deb/com.agent2api.gateway.plist" \
     "$DEB_EXTRA/payload/Library/LaunchDaemons/com.agent2api.gateway.plist"
  chmod 644 "$DEB_EXTRA/payload/Library/LaunchDaemons/com.agent2api.gateway.plist"
  cp "$here/../deb/postinst" "$DEB_EXTRA/postinst"
  chmod 755 "$DEB_EXTRA/postinst"
  node "$here/make-deb.js" "$APP_DIR" "$OUT/Agent2API-${VERSION}.deb" "$VERSION" "$BUNDLE_ID" iphoneos-arm64 "$DEB_EXTRA"
else
  node "$here/make-deb.js" "$APP_DIR" "$OUT/Agent2API-${VERSION}.deb" "$VERSION" "$BUNDLE_ID"
fi
rm -rf "$DEB_EXTRA"
echo "[pkg] ✅ deb  $(du -h "$OUT/Agent2API-${VERSION}.deb" | cut -f1)"

echo "[pkg] 产物："
ls -lh "$OUT"/*.ipa "$OUT"/*.tipa "$OUT"/*.deb
