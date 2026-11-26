#!/usr/bin/env bash
# 把两个上游仓库按**钉死的提交**取到同级目录，并打上本仓库的补丁。
#
# ── 为什么钉提交而不是跟 main ────────────────────────────────
# 本仓库的补丁是「对着某个提交的上下文」生成的：上游动一行，`git apply`
# 就可能冲突。钉住提交，构建结果可复现；升级上游是一次显式的动作
# （改这里的 SHA、重生成补丁、跑一遍 CI），而不是某天突然编不过。
#
# ── 目录布局是硬约定 ─────────────────────────────────────────
# `.cargo/config.toml` 与 `Cargo.toml` 里的路径依赖都是 `../gateway` 与
# `../providers-pack`，也就是「本仓库与两个上游仓库同级」。脚本因此把上游
# 放在本仓库的**兄弟目录**，与本机开发时的布局一致。
set -euo pipefail

GATEWAY_SHA="${GATEWAY_SHA:-e8bed7397aaf9d8962489074557c2f1f1a8d4f97}"
PACK_SHA="${PACK_SHA:-6a1c36c0a092630c031102bc3ed0ef0611c6c3d8}"
GATEWAY_URL="https://github.com/aimod-cc/Agent2API.git"
PACK_URL="https://github.com/ProvidersPlugin/Agent2Providers.git"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"
root="$(cd "$repo/.." && pwd)"

fetch() {
  local url="$1" sha="$2" dir="$3" patch="$4" name="$5"
  if [ ! -d "$dir/.git" ]; then
    echo "[sync] 克隆 $name"
    # 先只取需要的那个提交：两个仓库都不小，全量历史对 CI 是纯浪费。
    git init -q "$dir"
    git -C "$dir" remote add origin "$url"
  fi
  if ! git -C "$dir" cat-file -e "$sha^{commit}" 2>/dev/null; then
    echo "[sync] 取 $name @ $sha"
    git -C "$dir" fetch -q --depth 1 origin "$sha"
  fi
  git -C "$dir" checkout -q --force "$sha"
  git -C "$dir" reset -q --hard "$sha"
  git -C "$dir" clean -qfd

  echo "[sync] 给 $name 打补丁"
  # --3way：补丁上下文有微小漂移时用三方合并，比直接失败友好；
  # 真冲突会明确报出来，不会静默改错文件。
  git -C "$dir" apply --3way "$patch"
}

fetch "$GATEWAY_URL" "$GATEWAY_SHA" "$root/gateway" "$repo/patches/gateway.patch" gateway
fetch "$PACK_URL" "$PACK_SHA" "$root/providers-pack" "$repo/patches/pack.patch" providers-pack

echo "[sync] 完成"
echo "  gateway       $root/gateway @ $GATEWAY_SHA"
echo "  providers-pack $root/providers-pack @ $PACK_SHA"
