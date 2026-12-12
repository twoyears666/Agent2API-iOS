#!/usr/bin/env ruby
# frozen_string_literal: true

# 把「网关静态库 + Swift 桥 + 插件包资源」接进上游的 Capacitor Xcode 工程。
#
# ── 为什么不直接改 pbxproj 文本 ─────────────────────────────
# pbxproj 是「一堆 UUID 互指」的图，手改一处要同步改四处（PBXBuildFile /
# PBXFileReference / group children / build phase files），少一处就是
# 「Xcode 打开是空的」或「链接期找不到符号」。用 xcodeproj gem 走 API，
# 它自己维护那张图。
#
# ── 为什么这些都不进补丁 ───────────────────────────────────
# 补丁是「对着上游某个提交」的上下文，而 pbxproj 每次 cap sync 都会变
# （UUID 重排）。用脚本改，上游怎么变都不会冲突。

require 'xcodeproj'

project_path, lib_path, pack_path, app_dir = ARGV
abort '用法: patch-xcode.rb <App.xcodeproj> <libagent2api_ios_host.a> <pack 目录> <app 源码目录>' if [project_path, lib_path, pack_path, app_dir].any? { |v| v.nil? || v.empty? }

[project_path, lib_path].each do |path|
  abort "找不到 #{path}" unless File.exist?(path)
end
# 插件包目录可选：3.6 的插件是 wasm，不再随包内置 native 插件目录，
# 传空串或 - 表示不挂这个 folder reference。
with_pack = !pack_path.nil? && !pack_path.empty? && pack_path != '-'
if with_pack && !File.exist?(pack_path)
  abort "找不到 #{pack_path}"
end

project = Xcodeproj::Project.open(project_path)
target = project.targets.find { |t| t.name == 'App' }
abort '工程里没有 App target' if target.nil?

# 源码组：Capacitor 工程的 App 组指向 ios/App/App/
group = project.main_group.find_subpath('App', true)

# ── Swift 源文件 ────────────────────────────────────────────
%w[GatewayBridge.swift GatewayViewController.swift GatewaySettingsPlugin.swift BackgroundKeeper.swift GatewayDaemon.swift].each do |name|
  source = File.join(app_dir, name)
  abort "找不到 #{source}" unless File.exist?(source)
  next if group.files.any? { |f| f.display_name == name }

  ref = group.new_reference(source)
  target.add_file_references([ref])
  puts "[patch] + #{name}"
end

# ── C 头文件（不参与编译，只为在 Xcode 里能跳转）────────────
header = File.join(app_dir, 'agent2api_ios.h')
if File.exist?(header) && group.files.none? { |f| f.display_name == 'agent2api_ios.h' }
  ref = group.new_reference(header)
  # 头文件不进任何 build phase：它由 bridging header 引入
  puts "[patch] + agent2api_ios.h (#{ref.display_name})"
end

# ── 静态库：**不进** frameworks phase ──────────────────────
# 把 .a 加进 "Link Binary With Libraries" 时，Xcode 传给 ld 的是
# `-lagent2api_ios_host`，而库在 DerivedData 之外的绝对路径上，又没有
# `LIBRARY_SEARCH_PATHS` —— 链接期直接 `ld: library not found`。
# 所以改成把绝对路径写进 OTHER_LDFLAGS（见下面），ld 会按路径直接读。
puts "[patch] 静态库走 OTHER_LDFLAGS: #{lib_path}"

# ── 插件包目录：作为**文件夹引用**进 Copy Bundle Resources ──
# 必须是 folder reference（蓝色文件夹），否则 Xcode 会把 pack.json 与
# ui/ 里的文件摊平到 bundle 根，`Bundle.main.path(forResource: "pack")` 就找不到了。
if with_pack
  unless group.files.any? { |f| f.display_name == 'pack' && f.last_known_file_type == 'folder' }
    ref = group.new_reference(pack_path)
    ref.last_known_file_type = 'folder'
    target.resources_build_phase.add_file_reference(ref)
    puts '[patch] + pack/ (文件夹引用)'
  end
else
  puts '[patch] 跳过插件包目录（wasm 插件不需要随包内置）'
end

# ── 构建设置 ────────────────────────────────────────────────
target.build_configurations.each do |config|
  settings = config.build_settings

  settings['SWIFT_OBJC_BRIDGING_HEADER'] = 'App/App-Bridging-Header.h'

  # Rust 静态库要的系统库与链接参数：
  #   <绝对路径 .a>  直接按路径链接（见上面的说明）
  #   -lz            bundled SQLite（rusqlite 的 libsqlite3-sys）压/解压用
  #   -lc++          ring 的汇编胶水
  #   -framework Security            getrandom 取随机数用 SecRandomCopyBytes
  #   -framework SystemConfiguration 出网栈探测系统代理配置
  #   -framework CoreFoundation      CF 系列基础类型
  ld = settings['OTHER_LDFLAGS'] || '$(inherited)'
  ld = [ld].flatten.join(' ')
  unless ld.include?('agent2api_ios_host')
    # ── 为什么必须 -force_load ─────────────────────────────────
    # 静态库里的 .o 是「按需拉入」的：只有被引用的符号所在的那个 .o 才会
    # 进可执行文件。而 Rust 的 #[no_mangle] 函数从 Swift 侧经 bridging header
    # 调用时，引用关系有时不会被识别为强引用（尤其 Whole-Module-Opt 下），
    # 于是**整个静态库被丢掉** —— 表现为链接成功、App 里却没有一行 Rust 代码。
    # -force_load 强制把整个 .a 的所有 .o 都拉进来，是 iOS 链 Rust 静态库的
    # 标准做法（cargo-mobile2 / wasm-bindgen 的 iOS 模板都用它）。
    ld += %( -Wl,-force_load,"#{lib_path}" -lz -lc++ -framework Security -framework SystemConfiguration -framework CoreFoundation)
  end
  settings['OTHER_LDFLAGS'] = ld

  # 静态库里的 #[no_mangle] 符号靠 Swift 的引用被拉进来；开死代码剥离
  # 会把它们连同整块 Rust 代码丢掉，表现为「链接期找不到 agent2api_ios_start」。
  settings['DEAD_CODE_STRIPPING'] = 'NO'

  # 关掉 bitcode（Apple 已废弃，且 Rust 静态库不含 bitcode）
  settings['ENABLE_BITCODE'] = 'NO'
end

project.save
puts '[patch] 工程已更新'
