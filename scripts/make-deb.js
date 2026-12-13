#!/var/jb/usr/bin/env node
/**
 * 把 .app 打成越狱用的 .deb（不需要 dpkg-deb）。
 *
 * ── 为什么是 Node 而不是 Python ────────────────────────────
 * 原来这活是 `make-deb.py` 干的。改成 Node 有两个实际好处：
 *   · CI 的 macOS runner 与越狱设备上都有 Node（设备上 python3 是选装，
 *     而且 apt.procurs.us 在部分网络下不可达）；
 *   · 能在设备上直接跑一遍、自己验证 deb 的结构（tar 成员、权限、
 *     维护者脚本、daemon 载荷路径），不用每次都等 20 多分钟 CI。
 *
 * ── 为什么手搓 ar ──────────────────────────────────────────
 * deb 的格式本身极简：`!<arch>` 头 + 三段（debian-binary / control.tar.gz /
 * data.tar.gz），每段一个 60 字节的 ASCII 头。手写比装依赖更可预测。
 *
 * 用法：
 *   make-deb.js <App.app> <输出.deb> <版本号> [标识符] [架构] [extra目录]
 */

'use strict'

const fs = require('fs')
const path = require('path')
const zlib = require('zlib')

const BUNDLE_NAME = 'Agent2API.app'

/* ─── tar ────────────────────────────────────────────────── */

/**
 * 生成一个 ustar 头（512 字节）。
 *
 * 用 ustar 而不是 GNU：成员名都短，ustar 足够；GNU 的 long-name 扩展会让
 * 解析方多一条分支。字段偏移按 POSIX 规范，八进制、以 NUL 结尾。
 */
function tarHeader(name, { mode, size, type, linkname = '' }) {
  const header = Buffer.alloc(512, 0)
  const put = (offset, length, value) => {
    const text = String(value)
    if (text.length > length) throw new Error(`tar 字段溢出：${name} -> ${text}`)
    header.write(text, offset, length, 'ascii')
  }
  // 名字超过 100 字节时拆成 prefix + name（ustar 支持 155+100）
  let prefix = ''
  let base = name
  if (Buffer.byteLength(name) > 100) {
    const cut = name.lastIndexOf('/', name.length - 2)
    if (cut <= 0) throw new Error(`tar 成员名过长且无法拆分：${name}`)
    prefix = name.slice(0, cut)
    base = name.slice(cut + 1)
    if (Buffer.byteLength(prefix) > 155 || Buffer.byteLength(base) > 100) {
      throw new Error(`tar 成员名过长：${name}`)
    }
  }
  put(0, 100, base)
  put(100, 8, mode.toString(8).padStart(7, '0') + '\0')
  put(108, 8, '0000000\0') // uid
  put(116, 8, '0000000\0') // gid
  put(124, 12, size.toString(8).padStart(11, '0') + '\0')
  put(136, 12, '00000000000\0') // mtime = 0，保证逐字节可复现
  header.write(type, 156, 1, 'ascii')
  if (linkname) put(157, 100, linkname)
  put(257, 6, 'ustar\0')
  put(263, 2, '00')
  put(265, 32, 'root')
  put(297, 32, 'root')
  put(345, 155, prefix)
  // 校验和：先按 8 个空格算，再写入八进制
  header.fill(0x20, 148, 156)
  let sum = 0
  for (const byte of header) sum += byte
  put(148, 8, sum.toString(8).padStart(6, '0') + '\0 ')
  return header
}

function pad512(buffer) {
  const remainder = buffer.length % 512
  if (remainder === 0) return buffer
  return Buffer.concat([buffer, Buffer.alloc(512 - remainder, 0)])
}

/**
 * 打一份 gzip tar。
 *
 * 每个成员是下列之一：
 *   { disk, arc, forceMode? }              磁盘上的文件或目录
 *   { disk: null, arc, data, forceMode? }  内存里的内容（control / 维护者脚本）
 *
 * mtime / uid / gid 一律写死：同一份输入要产出**逐字节相同**的包，
 * 否则每次 CI 的产物哈希都不一样，没法比对。
 */
function tarGz(entries) {
  const chunks = []
  for (const entry of entries) {
    const { arc, forceMode } = entry
    // 内存数据
    if (entry.disk === null) {
      const data = entry.data
      chunks.push(
        tarHeader(arc, { mode: forceMode || 0o644, size: data.length, type: '0' }),
        pad512(data),
      )
      continue
    }
    const stat = fs.lstatSync(entry.disk)
    if (stat.isSymbolicLink()) {
      // POSIX tar：类型 '2'、size 0、目标写在 linkname 字段
      const target = fs.readlinkSync(entry.disk)
      chunks.push(
        tarHeader(arc, { mode: 0o777, size: 0, type: '2', linkname: target }),
      )
      continue
    }
    if (stat.isDirectory()) {
      chunks.push(
        tarHeader(arc.endsWith('/') ? arc : arc + '/', {
          mode: forceMode || (stat.mode & 0o777) || 0o755,
          size: 0,
          type: '5',
        }),
      )
      continue
    }
    const data = fs.readFileSync(entry.disk)
    chunks.push(
      tarHeader(arc, {
        mode: forceMode || (stat.mode & 0o777),
        size: data.length,
        type: '0',
      }),
      pad512(data),
    )
  }
  // 归档结尾：两个 512 字节全零块
  chunks.push(Buffer.alloc(1024, 0))
  return zlib.gzipSync(Buffer.concat(chunks), { level: 9 })
}

/* ─── ar ─────────────────────────────────────────────────── */

/** 一个 ar 成员：60 字节头 + 数据（奇数长度要补一个 \n）。 */
function arMember(name, payload) {
  const size = String(payload.length)
  const header = Buffer.from(
    name.padEnd(16) + '0'.padEnd(12) + '0'.padEnd(6) + '0'.padEnd(6) +
      '100644'.padEnd(8) + size.padEnd(10) + '`\n',
    'ascii',
  )
  if (header.length !== 60) throw new Error(`ar 头长度异常：${header.length}`)
  const body = payload.length % 2 ? Buffer.concat([payload, Buffer.from('\n')]) : payload
  return Buffer.concat([header, body])
}

/* ─── 收集文件 ───────────────────────────────────────────── */

function walkApp(appDir) {
  const entries = [{ disk: appDir, arc: `./Applications/${BUNDLE_NAME}` }]
  const visit = (current, arcDir) => {
    const names = fs.readdirSync(current).sort()
    for (const name of names) {
      const disk = path.join(current, name)
      const arc = `${arcDir}/${name}`
      const stat = fs.lstatSync(disk)
      entries.push({ disk, arc })
      if (stat.isDirectory()) visit(disk, arc)
    }
  }
  visit(appDir, `./Applications/${BUNDLE_NAME}`)
  return entries
}

function walkExtra(extraDir) {
  if (!extraDir) return []
  const root = path.join(extraDir, 'payload')
  if (!fs.existsSync(root) || !fs.statSync(root).isDirectory()) return []
  const entries = []
  const visit = (current, arcDir) => {
    const names = fs.readdirSync(current).sort()
    for (const name of names) {
      const disk = path.join(current, name)
      const arc = arcDir ? `${arcDir}/${name}` : `./${name}`
      const stat = fs.lstatSync(disk)
      entries.push({ disk, arc })
      if (stat.isDirectory()) visit(disk, arc)
    }
  }
  visit(root, '')
  return entries
}

function maintainerScripts(extraDir) {
  if (!extraDir) return []
  const found = []
  for (const name of ['preinst', 'postinst', 'prerm', 'postrm']) {
    const disk = path.join(extraDir, name)
    if (fs.existsSync(disk) && fs.statSync(disk).isFile()) {
      found.push({ disk, arc: `./${name}`, forceMode: 0o755 })
    }
  }
  return found
}

/* ─── main ───────────────────────────────────────────────── */

function main() {
  const [appDir, outPath, version, identifier = 'com.agent2api.mobile', arch = 'iphoneos-arm64', extraDir = ''] =
    process.argv.slice(2)
  if (!appDir || !outPath || !version) {
    console.error('用法: make-deb.js <App.app> <输出.deb> <版本号> [标识符] [架构] [extra目录]')
    return 2
  }
  if (!fs.existsSync(appDir) || !fs.statSync(appDir).isDirectory()) {
    console.error(`找不到 ${appDir}`)
    return 1
  }

  // ── control ──────────────────────────────────────────────
  let installedBytes = 0
  const countBytes = (dir) => {
    for (const name of fs.readdirSync(dir)) {
      const full = path.join(dir, name)
      const stat = fs.lstatSync(full)
      if (stat.isDirectory()) countBytes(full)
      else installedBytes += stat.size
    }
  }
  countBytes(appDir)
  const installedKb = Math.floor(installedBytes / 1024)

  const control = [
    `Package: ${identifier}`,
    'Name: Agent2API',
    `Version: ${version}`,
    `Architecture: ${arch}`,
    'Description: Agent2API 网关（网关与提供商插件跑在本机进程内）',
    'Maintainer: Agent2API-iOS',
    'Section: Networking',
    'Priority: optional',
    `Installed-Size: ${installedKb}`,
    '',
  ].join('\n')

  // ── control.tar.gz ───────────────────────────────────────
  const controlEntries = [{ disk: null, arc: './control', data: Buffer.from(control, 'utf8'), mode: 0o644 }]
  for (const script of maintainerScripts(extraDir)) {
    controlEntries.push({
      disk: script.disk,
      arc: script.arc,
      data: fs.readFileSync(script.disk),
      mode: 0o755,
    })
  }
  // 用统一的 tar 生成器（磁盘文件走 disk，内存数据走 data）
  const controlTar = tarGz(
    controlEntries.map(entry =>
      entry.disk
        ? { disk: entry.disk, arc: entry.arc, forceMode: entry.mode }
        : { disk: null, arc: entry.arc, data: entry.data, forceMode: entry.mode },
    ),
  )

  // ── data.tar.gz ──────────────────────────────────────────
  const extraEntries = walkExtra(extraDir)
  if (extraEntries.length) {
    console.log(`[deb] 额外载荷 ${extraEntries.length} 项（daemon / LaunchDaemon）`)
  }
  const dataTar = tarGz(walkApp(appDir).concat(extraEntries))

  const payload = Buffer.concat([
    Buffer.from('!<arch>\n', 'ascii'),
    arMember('debian-binary', Buffer.from('2.0\n', 'ascii')),
    arMember('control.tar.gz', controlTar),
    arMember('data.tar.gz', dataTar),
  ])

  fs.writeFileSync(outPath, payload)
  console.log(
    `[deb] ${outPath}  ${(payload.length / 1024 / 1024).toFixed(1)} MB  (${installedKb} KB 安装后)`,
  )
  return 0
}

process.exit(main())
