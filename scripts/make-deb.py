#!/usr/bin/env python3
"""把 .app 打成越狱用的 .deb（不需要 dpkg-deb）。

── 为什么手搓 ar ──────────────────────────────────────────
GitHub 的 macOS runner 上没有 dpkg-deb，装一套 dpkg 只为了打一个包不值。
deb 的格式本身极简：`!<arch>` 头 + 三段（debian-binary / control.tar.gz /
data.tar.gz），每段一个 60 字节的 ASCII 头。手写比装依赖更可预测。

用法：
  make-deb.py <App.app> <输出.deb> <版本号> [标识符] [架构]
"""

import io
import os
import sys
import tarfile
import time

BUNDLE_NAME = "Agent2API.app"


def tar_bytes(root_name: str, entries: list[tuple[str, str]]) -> bytes:
    """按 (磁盘路径, 归档内路径) 列表打一份 gzip tar。

    手工指定 mtime/uid/gid：同一份输入要产出**逐字节相同**的包，
    否则每次 CI 的产物哈希都不一样，没法比对。
    """
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz", format=tarfile.GNU_FORMAT) as tar:
        for disk_path, arc_path in entries:
            info = tar.gettarinfo(disk_path, arcname=arc_path)
            info.mtime = 0
            info.uid = 0
            info.gid = 0
            info.uname = "root"
            info.gname = "root"
            if info.isreg():
                with open(disk_path, "rb") as handle:
                    tar.addfile(info, handle)
            else:
                # 目录与符号链接不需要内容
                tar.addfile(info)
    return buffer.getvalue()


def ar_member(name: str, payload: bytes) -> bytes:
    """一个 ar 成员：60 字节头 + 数据（奇数长度要补一个 \\n）。"""
    header = f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(payload):<10}`\n"
    assert len(header) == 60, len(header)
    body = payload + (b"\n" if len(payload) % 2 else b"")
    return header.encode("ascii") + body


def walk(app_dir: str) -> list[tuple[str, str]]:
    """递归收集 .app 里的一切，归档路径统一放在 Applications/ 下。"""
    entries: list[tuple[str, str]] = []
    entries.append((app_dir, f"./Applications/{BUNDLE_NAME}"))
    for current, dirs, files in os.walk(app_dir):
        dirs.sort()
        files.sort()
        rel = os.path.relpath(current, app_dir)
        arc_dir = f"./Applications/{BUNDLE_NAME}" if rel == "." else f"./Applications/{BUNDLE_NAME}/{rel}"
        for name in dirs:
            entries.append((os.path.join(current, name), f"{arc_dir}/{name}"))
        for name in files:
            entries.append((os.path.join(current, name), f"{arc_dir}/{name}"))
    return entries


def main() -> int:
    if len(sys.argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    app_dir, out_path, version = sys.argv[1], sys.argv[2], sys.argv[3]
    identifier = sys.argv[4] if len(sys.argv) > 4 else "com.agent2api.mobile"
    arch = sys.argv[5] if len(sys.argv) > 5 else "iphoneos-arm64"

    if not os.path.isdir(app_dir):
        print(f"找不到 {app_dir}", file=sys.stderr)
        return 1

    # ── control ────────────────────────────────────────────
    # 版本号用 deb 的口径（只允许数字、字母、. + ~ -），上游的 3.4.2 直接可用。
    installed_kb = int(sum(
        os.path.getsize(os.path.join(current, name))
        for current, _, files in os.walk(app_dir)
        for name in files
    ) / 1024)
    control = (
        f"Package: {identifier}\n"
        f"Name: Agent2API\n"
        f"Version: {version}\n"
        f"Architecture: {arch}\n"
        f"Description: Agent2API 网关（网关与提供商插件跑在本机进程内）\n"
        f"Maintainer: Agent2API-iOS\n"
        f"Section: Networking\n"
        f"Priority: optional\n"
        f"Installed-Size: {installed_kb}\n"
    )

    # control.tar.gz 里只有一个小文本文件，直接构造比落临时文件干净
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz", format=tarfile.GNU_FORMAT) as tar:
        data = control.encode("utf-8")
        info = tarfile.TarInfo("./control")
        info.size = len(data)
        info.mode = 0o644
        info.mtime = 0
        info.uid = info.gid = 0
        info.uname = info.gname = "root"
        tar.addfile(info, io.BytesIO(data))
    control_tar = buffer.getvalue()

    data_tar = tar_bytes(BUNDLE_NAME, walk(app_dir))

    payload = (
        b"!<arch>\n"
        + ar_member("debian-binary", b"2.0\n")
        + ar_member("control.tar.gz", control_tar)
        + ar_member("data.tar.gz", data_tar)
    )

    with open(out_path, "wb") as handle:
        handle.write(payload)

    print(f"[deb] {out_path}  {len(payload) / 1024 / 1024:.1f} MB  ({installed_kb} KB 安装后)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
