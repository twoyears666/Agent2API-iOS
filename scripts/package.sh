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
if ! strings -a "$APP_DIR/$EXEC_NAME" | grep -q 'ios-host'; then
  echo "[pkg] ❌ 可执行文件里没有 Rust 宿主的代码（ios-host 字符串不存在）—— 静态库没链上" >&2
  # ── 诊断 ──────────────────────────────────────────────────
  echo "[pkg] 可执行文件里找得到的 a2a/agent/swift 相关串：" >&2
  strings -a "$APP_DIR/$EXEC_NAME" | grep -iE 'a2a|agent2api|gateway|rust' | sort -u | head -8 >&2 || true
  echo "[pkg] 静态库本身有 ios-host 吗：" >&2
  strings -a "${LIB_PATH:-}" 2>/dev/null | grep -c 'ios-host' >&2 || true
  exit 1
fi
echo "[pkg] ✅ 静态库已链入"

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
# 主可执行文件与所有内嵌 Mach-O 都要签；漏一个，TrollStore 装上会闪退
# （它加载未签名的 dylib 时内核直接拒绝）。
# 只有**主可执行文件**带 JIT 权限，dylib/framework 用普通 ad-hoc：
# 权限是进程级的，挂在主二进制上一次就够，散到每个库上反而多余。
EXEC_PATH="$OUT/tipa/Payload/$(basename "$APP_DIR")/$EXEC_NAME"
ldid -S"$ENT" "$EXEC_PATH"
find "$OUT/tipa/Payload" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) -print0 |
  while IFS= read -r -d '' binary; do
    [ "$binary" = "$EXEC_PATH" ] && continue
    if file -b "$binary" | grep -q 'Mach-O'; then
      ldid -S "$binary"
    fi
  done
( cd "$OUT/tipa" && zip -qry "../Agent2API-${VERSION}.tipa" Payload )
rm -rf "$OUT/tipa"
echo "[pkg] ✅ tipa $(du -h "$OUT/Agent2API-${VERSION}.tipa" | cut -f1)（已带 JIT 权限）"

# ── ③ deb：越狱安装 ────────────────────────────────────────
python3 "$here/make-deb.py" "$APP_DIR" "$OUT/Agent2API-${VERSION}.deb" "$VERSION" "$BUNDLE_ID"
echo "[pkg] ✅ deb  $(du -h "$OUT/Agent2API-${VERSION}.deb" | cut -f1)"

echo "[pkg] 产物："
ls -lh "$OUT"/*.ipa "$OUT"/*.tipa "$OUT"/*.deb
