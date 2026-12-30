# SysPeek

高性能 macOS 资源监控：菜单栏 App + 命令行双模式。

**核心设计约束：热路径上不启动任何子进程、不解析任何文本、不做多余的内存分配。**
所有数据都直接来自 Mach trap、BSD 系统调用和 IOKit，而不是 `ps` / `top` / `vm_stat` / `netstat` / `pmset` 的输出。

```
SysPeek  ·  Apple M1  ·  macOS 26.5.2  ·  运行 10天 23小时  ·  465 进程  ·  采样 5.43 ms
──────────────────────────────────────────────────────────────────────────────────────────
CPU   [███░░░░░░░░░░░░░]  21.7%   用户 14.8%  系统  6.9%   负载 3.73 3.75 4.00   P:4 E:4
      每核心 ▃▃▃▃▂▁▁▁
内存  [████████████░░░░]  76.9%   6.1 GB / 8.0 GB   交换 3.1 GB / 4.0 GB   压力 警告
      App 1.9 GB  ·  联动 1.2 GB  ·  压缩 3.0 GB  ·  缓存 1.1 GB  ·  空闲 247 MB
GPU   [██░░░░░░░░░░░░░░]  13.0%   显存 200 MB   渲染器 1%
网络  ↓    5.4 KB/s   ↑   10.8 KB/s   en0 ↓5.4K/s ↑10.8K/s
磁盘  R    130 KB/s   W       0 B/s   Macintosh HD 95.9 GB 可用 / 228 GB (58%)
电池  88%  使用电池  -9.9 W   剩余 7 小时 17 分   循环 215 次   健康 85.2%   36.6°C
温度  CPU 56.5°C   GPU 45.2°C   风扇 1189 RPM   热压力 正常
进程  465 个 · 可采样 289 · 按 CPU 排序 · 显示前 8
  PID       CPU%     内存          磁盘 读/写    能耗  唤醒/s  名称
  17185     12.8   464 MB               0 / 0  0.10 W      63  Google Chrome Helper
```

---

## 目录结构

```
SysPeek/
├── Package.swift
├── Sources/
│   ├── SysPeekCore/            # 采样引擎（零依赖，可单独作为库使用）
│   │   ├── Support.swift           Mach 时钟、sysctl、os_unfair_lock、环形缓冲
│   │   ├── Models.swift            全部不可变快照类型（Codable / Sendable）
│   │   ├── CPUSampler.swift        聚合 + 每核心 tick
│   │   ├── MemorySampler.swift     host_statistics64 / vm.swapusage / 内存压力
│   │   ├── ProcessSampler.swift    proc_pid_rusage(RUSAGE_INFO_V6)
│   │   ├── NetworkSampler.swift    sysctl(NET_RT_IFLIST2) + 复用缓冲区
│   │   ├── DiskSampler.swift       getmntinfo + IOKit IOBlockStorageDriver
│   │   ├── BatterySampler.swift    IOKit AppleSmartBattery
│   │   ├── ThermalSampler.swift    SMC + IOHIDEventSystem + 热压力
│   │   ├── GPUSampler.swift        IOKit IOAccelerator PerformanceStatistics
│   │   ├── MonitorEngine.swift     采样调度与快照发布
│   │   └── Format.swift            字节/速率/时长/进度条/ANSI
│   ├── SysPeekCLI/main.swift      命令行
│   ├── CDDC/                      外接显示器 DDC/CI 音量传输（源自 m1ddc，MIT）
│   └── SysPeekApp/                菜单栏 App（AppKit NSStatusItem + 自绘 Popover 面板，无 SwiftUI）
├── Assets/                     AppIcon.png（1024 源图）+ AppIcon.icns（打包用）
├── Tests/SysPeekCoreTests/     57 项单元 + 集成测试（含真实硬件集成测试，CI 上仅关闭 SMC/IOReport 两项）
└── scripts/build-app.sh        构建并打包 .app（自动带上 AppIcon）
```

---

## 构建与运行

```bash
cd SysPeek

# 命令行：直接跑
swift run syspeek                 # 终端内实时刷新
swift run syspeek -o              # 采样一次

# 菜单栏 App（构建 + 打包 + 启动）
./scripts/build-app.sh --run
# 产物：dist/SysPeek.app  和  dist/syspeek

# 测试
swift test
```

要求：macOS 14+、Swift 6.0+（Xcode 16+）。无第三方依赖。

---

## 命令行用法

```
采样:
  -i, --interval <秒>   采样间隔, 0.05~86400 (默认 1.0)
  -n, --count <次>      采样指定次数后退出 (与 -o/-w 互斥)
  -o, --once            只输出一次 (与 -n/-w 互斥)
  -w, --watch           持续输出, 管道/重定向中同样持续 (与 -n/-o 互斥)
      --warmup <秒>     首次采样前的预热时间, 0~60, 可被 Ctrl-C 中断 (默认 0.35)

进程:
  -t, --top <n>         进程榜条数, 0 表示全部 (默认 8)
  -s, --sort <键>       cpu | memory | disk | energy | wakeups | pid | name (默认 cpu)
      --no-processes    不采集进程

模块开关:
      --no-network --no-disk --no-battery --no-thermal --no-gpu --no-media

输出:
  -c, --cores           显示每核心占用
  -j, --json            输出 JSON (持续模式下为 JSON Lines)
  -C, --compact         单行紧凑输出
  -p, --plain           纯文本, 不使用 ANSI 颜色与光标重绘 (NO_COLOR 同效)
      --smc             打印 SMC 键诊断（排查风扇/温度不可用）
      --sensors         列出全部 HID 温度传感器及其归属角色
  -h, --help            显示本帮助
  -v, --version         显示版本
```

未指定 `-n` / `-o` / `-w` 时：**终端里持续刷新，管道里只输出一次**（`syspeek | cat` 不会刷屏）。
显式指定 `-w` 时在管道/重定向中也持续输出（JSON Lines 逐行写出，下游关闭即正常退出）；
`-n` / `-o` / `-w` 互斥，同时给出会报参数错误。TTY 下实时刷新使用备用屏幕缓冲，退出后还原终端；
支持 `NO_COLOR` 环境变量禁用 ANSI 颜色；SIGINT/SIGTERM 以 `128+信号值`（130/143）退出。

```bash
syspeek -o -j | jq .memory.usedFraction      # 脚本集成
syspeek -o -C                                # 状态栏风格
syspeek -i 0.5 -t 15 -s memory               # 每 0.5 秒按内存排序
syspeek -o -j -t 0 > all.json                # 导出全部进程
```

`--json` 输出的 `sampleDuration` 是本次采样自身耗时，UI 底部的"采样开销"就是它——一个监控工具应该如实报告自己的成本。

---

## 性能设计

在 M1（8 GB / 8 核）实测，完整采样（含进程榜、温度、GPU、电池）：

| 模块 | 单次耗时 | 说明 |
|---|---:|---|
| 进程表（~500 进程） | ~5.0 ms | `proc_pid_rusage` 每进程一次系统调用 |
| 温度传感器 | ~4.5 ms (M1) / ~6.6 ms (M5)，每 **3 s** | HID IPC；每个角色最多轮询 6 个传感器 |
| CPU / 内存 / 网络 / 磁盘 / GPU / 电池 | < 1 ms | Mach trap + 复用缓冲区 |
| **完整 tick（含温度刷新）** | **~9 ms** | 1 Hz 下约占单核 0.9%，摊薄后 ~0.4% |

菜单栏 App 收起时只采集菜单栏需要的数据（CPU、内存、网络 ↓/↑、磁盘 R/W），间隔 3 秒，
且只在状态栏文字真的变化时才更新按钮；默认双组两行、细分隔线定宽显示：
```
CPU 14 │ ↓ 2.2M ↑ 77K
MEM 72 │ R 3.3M W 12K
```
（左侧 9 pt 小标签 + 11 pt 等宽数值，右侧 10 pt 符号 + 11 pt 等宽数值，中间以低透明度细分隔线
分组；所有数值同为 11 pt SF Mono 中等字重、同行共享基线，文字原点对齐像素网格。标签列、数值
列、符号列、速率列都有固定宽度，数值预留 3 位、速率预留 4 字符，读数位数变化时状态栏宽度不变；
模板图标宽约 159.5 pt，状态栏项宽约 176 pt）。
在 Apple M5 / macOS 27 上实测：**收起时 ~0.2% 单核**（大部分花在状态栏文字更新本身，
macOS 27 每次 `NSStatusItem` 标题更新约 10–15 ms，走 MenuBarAgent XPC）；
面板展开（1 秒刷新、完整采集，菜单栏也持续同步更新，最多每秒一次）时约 **2–3% 单核**，
较旧版菜单栏实现的 5–11% 明显下降。
较旧的 M1 上进程表更短、不触发 M5 的媒体计数器退避，采样部分成本会略低。

内存（`phys_footprint`，活动监视器口径）实测：刚启动 **~15 MB**；打开过一次面板并关闭后 **~23–25 MB**；
面板打开时约 **80 MB**——其中引擎 + 视图堆约 25 MB，其余约 50 MB 是 macOS 27 为"可见且每秒更新"的窗口
分配的 GPU 合成缓冲（IOSurface / IOAccelerator / owned graphics）。后者是系统窗口成本：
同一台机器上一个只有 80 行文字、每秒变化一次的 380×647 测试窗口也会从 16 MB 跳到 ~69 MB；
采样引擎单独运行只有 ~11 MB，所以内存大头在 UI/窗口层，不在采样核心。

关键取舍：

- **`proc_pid_rusage(RUSAGE_INFO_V6)` 一个系统调用拿全部指标。** 单次调用同时返回 CPU 时间、物理占用（`ri_phys_footprint`，与活动监视器的"内存"一致）、磁盘读写、能耗（纳焦耳）、唤醒次数、退休指令数和周期数。若改用 `ps`/`top` 或每个指标一次 `proc_pidinfo`，成本高一到两个数量级。
- **名字解析是惰性的。** 排序是纯数值的，所以只有进入 Top-K 的进程才去 `proc_name`/`proc_pidpath`，并且按 PID 缓存。每 tick 解析约 8 个名字，而不是 500 个——这是首次采样从 60 ms 降到 5 ms 的主要原因。
- **聚合 CPU 与每核心 CPU 走两条路。** `host_statistics(HOST_CPU_LOAD_INFO)` 返回一个栈上结构体、零分配，用于常态 1 Hz 循环；`host_processor_info` 每次都要 `vm_allocate`/`vm_deallocate` 一块内存，只在每核心视图真的显示时才调用。
- **网络零分配。** `sysctl(NET_RT_IFLIST2)` 写入我们自己持有并复用的缓冲区；`getifaddrs` 每次调用都要 malloc/free 整张接口表。
- **IOKit 句柄缓存。** 磁盘和 GPU 的 `io_registry_entry_t` 只枚举一次并保留，之后只读属性。注册表枚举才是贵的部分；句柄失效（磁盘弹出）时才重新枚举。
- **温度读得慢是刻意的，而且要限流。** `IOHIDServiceClientCopyEvent` 是一次约 1 ms 的 IPC 往返，系统会发布 40~60 个温度服务，全读一遍要 52 ms。所以：按 3 秒刷新并缓存（温度是秒级信号），按角色过滤到有意义的几类，并且**每个角色最多轮询 6 个** —— 同一封装内的 die 传感器彼此只差约 1 °C，而 SysPeek 上报的是最大值，把 M5 上全部 24 个都读一遍只会多花 17 ms、结果差不到 1 °C。热压力是廉价的进程内读取，仍然每次都刷新。
- **`os_unfair_lock` 而非自旋锁。** 竞争时把线程直接交给内核，而不是空转烧核——对一个专门用来观察功耗的工具来说，这一点尤其重要。
- **定时器带 leeway。** 内核可以把我们的唤醒与其它唤醒合并，而不是为我们单独唤醒 CPU。`MonitorEngine.Configuration.leeway` 就是这个参数。
- **菜单栏和面板全部用 AppKit，不链接 SwiftUI。** 状态栏只用一个 `NSStatusItem`，标题仅在文字变化时写入；收起态每 3 秒采样一次，展开后按用户间隔采样但标题最多每秒更新一次（macOS 27 单次状态栏更新约 10–15 ms，成本高于采样本身）。面板是一个自绘的 `PopoverView`：用量条、迷你曲线、核心柱状图、文字直接画进 `layer`；只有排序/刷新间隔两个 `NSPopUpButton`、活动监视器/退出/静音按钮与音量滑块是子视图。
- **启动与展开不阻塞主线程。** `MediaEngineSampler`（IOReport 全通道枚举 ~40–60 ms）与 `ThermalSampler`（SMC/HID）按作用域惰性创建；启动基线在引擎队列异步建立；打开面板先显示已有快照，再异步补采全量数据。收起态同时维护进程与每核心 tick 的轻量基线，展开首帧即是真实速率而不是 0。面板用按需创建、关闭即释放的 borderless `NSPanel`；应用不再初始化 SwiftUI/Combine，刚启动 15 MB，关闭面板后回到 ~23 MB（SwiftUI 版本关闭后仍保持 ~46–51 MB）。macOS 27 上避免 `nonactivatingPanel`，它会把可见窗口推入额外的 GPU 合成路径，多出 ~50 MB。
- **媒体引擎计数器的退避。** M5 上 `PMP / Energy` 只有 `events` 通道、`AVD` 通道订阅成功但永不出现在样本里，而 `IOReportCreateSamples` 即使只订阅 5 个通道也要 ~10 ms/次。确认"既没有可用 `mJ` 能量通道、连续两次 delta 也没有解码通道"后，采样器进入 60 秒休眠，只保留 `available=true, decoderReporting=false`（UI 仍如实显示"不可读"），不再每 2 秒付这 10 ms。M1 上首个 delta 就能看到解码通道（即使空闲也报 0），不会触发退避。

---

## 数据来源与已知限制

| 指标 | 来源 | 无特权可用 |
|---|---|---|
| CPU 总体 / 每核心 | `host_statistics`, `host_processor_info` | ✅ |
| 内存 / 压缩 / 交换 / 压力 | `host_statistics64`, `sysctl vm.swapusage`, `kern.memorystatus_vm_pressure_level` | ✅ |
| 进程 CPU/内存/IO/能耗/唤醒/IPC | `proc_pid_rusage(RUSAGE_INFO_V6)` | ⚠️ 仅当前用户的进程 |
| 网络速率 | `sysctl(NET_RT_IFLIST2)` → `if_msghdr2.if_data64` | ✅ |
| 磁盘容量 / 吞吐 | `getmntinfo`, IOKit `IOBlockStorageDriver` | ✅ |
| 电池 | IOKit `AppleSmartBattery` | ✅ |
| GPU 利用率 | IOKit `IOAccelerator.PerformanceStatistics` | ✅ |
| **媒体引擎（硬解状态 / 功耗）** | **IOReport `libIOReport.dylib`** | ✅ 仅 M1 世代 |
| CPU/GPU/电池温度 | `IOHIDEventSystemClient`（私有 API，`dlsym` 加载） | ✅ |
| 风扇转速 | SMC `FNum` / `F<n>Ac` | ✅ |
| 热压力 | `ProcessInfo.thermalState` | ✅ |

### 限制 1：读不到其他用户的进程（macOS 硬限制）

`proc_pid_rusage` 对属于其他用户的进程返回 `EPERM`。这不是本项目的缺陷：
`/bin/ps` 和 `/usr/bin/top` 能读到，是因为它们是 **setuid root** 且带有
`com.apple.system-task-ports.read` 权限；活动监视器是系统 App。无特权时内核
还会把 `kinfo_proc.p_pctcpu` 清零，所以 `sysctl(KERN_PROC_ALL)` 也拿不到 CPU。

SysPeek 的做法是**如实报告**：完整采集所有有权限的进程，并把剩余数量明确标为"受限"：

```
⚠ 175 个系统进程（WindowServer、kernel_task 等）属于其他用户，macOS 限制无特权进程读取其指标；用 sudo 运行可完整显示
```

`sudo syspeek` 即可解锁全部进程。UI 里显示为 `可采样 289/465`，
`processCount = processReadableCount + processRestrictedCount` 是恒等式，有测试保证。

### 限制 2：网络字节计数器被内核截断到 32 位

在 macOS 27 上，ad-hoc 签名的二进制通过 `NET_RT_IFLIST2` 读到的 `if_data64.ifi_ibytes`
和 `ifi_obytes` **都是低 32 位**：一台已接收 17.8 GB 的机器读回来是 644 MB
（17,822,115,415 mod 2³² = 642,246,231）；已发送 11.7 GB 的 en0 读回 3.1 GB
（11,728,796,474 mod 2³² = 3,138,861,882）。`netstat` 与平台签名的进程能看到完整
64 位值，`getifaddrs` 同样只给截断值——所以这不是解析偏移问题。

对**速率**没有影响（低 32 位的增量仍是真实增量，只要两次采样间流动量小于 4 GB），
但接收和发送计数器各自每 4 GB 回绕一次。`NetworkSampler.wrappingDelta` 仅在旧值接近
32 位上限（≥ 0xF000_0000）且新值跌回低处时按回绕重建；其余下降视为接口复位
（睡眠唤醒、USB 网卡重枚举、VPN 重连），本帧速率记 0 并重建基线，不再产生 4 GB/s
假尖峰——有测试覆盖。

### 限制 3：温度传感器命名随 SoC 世代变化

Apple 在不同世代用了完全不同的传感器命名，所以这不是"一次写死、到处能跑"的地方：

| | M1 (MacBookPro17,1) | M5 (Mac17,2) |
|---|---|---|
| CPU | `pACC MTR Temp Sensor*`、`eACC MTR Temp Sensor*`、`SOC MTR Temp Sensor*` | `PMU tdie1..14`、`PMU2 tdie1..10` |
| GPU | `GPU MTR Temp Sensor*`（可读，实测 ~40-45 °C） | HID 里**没有**（见下） |
| 无关但存在 | `PMU tdie*`（PMU 域，非核心域）、`ANE`、`ISP` | `PMU tdev*`、`PMU tcal`（校准基准，恒为 ~52 °C） |

**M5 的 GPU 温度：硬件有，通道没有。**
M5 的 PMU 配置空间（`ioreg` 里的 `IOReportLegend`）中存在
`die0-temp-sensor-mtr_top_agx-*` —— `agx` 即 Apple 的 GPU 模块。
但它既不在 HID 温度集合里（41 个传感器，0 个含 GPU），SMC 的 `Tg0D`/`Tg0L`/`TG0D` 等键
也全部返回 `key not found`。要够到它得走 PMU/IOReport 通道，而那需要 root：

```
$ powermetrics -n 1 -i 100 --samplers thermal
powermetrics must be invoked as the superuser
```

所以 M5 上 `gpuTemperature` 是 `nil`，CLI 和菜单栏都**整段省略** GPU 温度，
而不是显示 `0 °C` 或 `—` 这类会被误读成真实读数的占位符。M1 上则正常显示。

所以匹配规则是**两层**的：

1. 先用具体族（`pACC`/`eACC`/`sACC`/`SOC`/`CPU`）。M1 走这条，`PMU tdie` 被有意排除 ——
   它属于另一个域，混进来会悄悄改变"CPU 温度"的定义，还多 15 次 IPC。
2. 只有当整台机器**一个**具体族都没有时，才退回到 `tdie`。M5 走这条。

判断"是否要启用 fallback"必须看整份传感器列表，所以分类是**批量**做的而不是逐个名字判断。

换到不熟悉的机器上先跑这个：

```zsh
syspeek --sensors
```

它会列出所有传感器、读数和 SysPeek 分配的角色（`—` 表示已存在但被忽略）。

---

## 实机验证过程中修掉的五个真实 bug

这三个都不是编译错误，而是"看起来完全正常但数值是错的"，值得记录：

**1. `rusage_info` 的 CPU 时间是 mach 绝对时钟单位，不是纳秒。**
Apple 文档写的是纳秒，在 Intel 上 timebase 为 1/1 所以两者恰好相等；Apple Silicon
的 timebase 是 125/3，直接除以 10⁹ 会把占满一个核心的进程报成 **2.4% 而不是 100%**。
发现方式是拿 `yes` 进程和 `top` 对照：比值 41.67 正好是 timebase。
现在统一走 `machDeltaToSeconds`。

**2. `proc_pid_rusage` 的 `rusage_info_t *` 参数在 C 里被当作目标地址直接使用。**
原型写的是 `void **`，但内核把结构体写到那个地址上。传入"存放指针的变量的地址"会让内核
把 464 字节结构体写进栈上 → 立刻 SIGBUS。必须传 `&usage` 本身。

**3. SMC 的两个字节序陷阱，任一都会让所有键返回 `0x84`（key not found）。**
- 四个字符要先打包成 big-endian fourCC 整数，再**按主机字节序**写入。按字符串顺序写入得到的是反过来的值。
- `keyInfo` 字段是主机字节序，而 SMC 的**值**载荷里 `sp78`/`fpe2`/`ui32` 是大端，`flt ` 却是主机小端。
  把 `flt ` 当大端解码，会让 1193 RPM 的风扇读数变成 5.45e+25。

三个 bug 都已在测试里钉死（`SMCDecodeTests`、`CounterMathTests`）。

另外两个是**移植到第二台机器才暴露**的问题：

**4. 温度传感器名单按 M1 硬编码，在 M5 上匹配不到任何东西。**
M5 一个 CPU/GPU 温度都不显示。修法是两层匹配规则 + 批量分类（见上面「限制 3」），
并加了 `--sensors` 诊断。回归测试同时覆盖 M1 和 M5 两代命名。

**5. 我的性能测量方法本身是错的。**
`syspeek -o` 的预热是 0.35 秒，而温度缓存是 3 秒 —— 所以测到的"采样耗时"其实是**缓存命中**，
真实成本被掩盖了（7.5 ms 实测值 vs 30.5 ms 真实值）。改用 `-n 2 -i 4` 让第二个采样点
必然触发真实温度刷新后，才发现 `tdie` 规则把刷新成本推到了 19~23 ms。
修正后（每角色限流 6 个）降到 4.5 ms (M1) / 6.6 ms (M5)。

**关于 `--json` 的一个约定：** 值为 `nil` 的可选字段（如 M5 上的 `gpuTemperature`）
**不会出现在 JSON 里**，而不是出现为 `null`。Python 用 `d.get(...)`，`jq` 里缺失键与
`null` 等价，所以脚本不受影响；但如果你要按固定 schema 解析，需要容忍键缺失。

---

## 作为库使用

`SysPeekCore` 不依赖 AppKit，可以单独引入：

```swift
import SysPeekCore

var configuration = MonitorEngine.Configuration()
configuration.interval = 1.0
configuration.scope = .standard          // 或 .minimal / .full

let engine = MonitorEngine(configuration: configuration)
engine.prime()                            // 建立增量基线（或 primeAsync() 不阻塞调用线程）
Thread.sleep(forTimeInterval: 0.4)

let snapshot = engine.sampleNow()
print(snapshot.cpu.usage, snapshot.memory.usedFraction)

// 持续采样
engine.onUpdate = { snapshot in print(snapshot.processes.count) }
engine.start()

// 运行时按需增减工作量：菜单栏收起时只留两次 Mach 调用
engine.updateScope { $0.processes = false; $0.thermal = false }
engine.updateInterval(3.0)
```

`SamplingScope` 是主要的功耗开关：关掉的模块完全不会被调用，
而不是调用后丢弃结果。

---

## 媒体引擎：为什么「GPU 没满而 CPU 99%」

`GPUSample.utilization` 来自 `IOAccelerator.PerformanceStatistics."Device Utilization %"`，
它量的是 **3D 管线**。而视频解码在 Apple Silicon 上跑在**独立的硬件块**（AppleAVD），
根本不经过 3D 管线 —— 所以放 8K 视频时 GPU 显示 15% 是完全正常的。实测过一个典型场景：

```
Chrome 播放 8K AV1 YouTube
  GPU 3D 引擎            15%      ← 与解码无关
  Google Chrome Renderer 612%     ← 8 个线程叫 dav1d-worker
  VideoToolbox           从未出现在调用栈上
```

`dav1d` 是 **AV1 的软件解码器**。M1 的解码硬件块（`ioreg -c AppleAVD`）只声明了
`AVCSupported` / `HEVCSupported`，**没有任何 VP9/AV1 的键**；M5 的则多了
`IOAVDAV1DecodeCapabilities`。AV1 硬解是 M3 才加入的。

### 指标怎么来的

IOReport 的 `PMP / Energy Counters` 给出 `VDEC`（解码器）等块的能耗（mJ），
`AMC Stats / Perf Counters` 给出解码器的内存流量（字节）。解码器流量是主判据，
因为它的对比度极大：

| 状态 | VDEC 流量 | 解码功耗 |
|---|---|---|
| 空闲 | **0 B/s** | **0.0000 W** |
| 硬解 H.264 1080p | **~15 GB/s** | 0.0056 W |

（功耗那一列虽然真实但只有几毫瓦，短窗口下会被计数器 1 mJ 的量化噪声淹没 ——
所以显示用的是流量，功耗只放进 JSON。）

```
GPU   [████░░░░░░░░░░░░]  11.0%   显存 348 MB   3D 0.1 W   媒体引擎 空闲
GPU   [████░░░░░░░░░░░░]   0.0%   显存 174 MB   3D 0.1 W   媒体引擎 硬解中 14.5 GB/s
```

### 三个必须处理的工程细节

**1. 订阅必须收窄。** `IOReportCreateSamples` 会遍历订阅里的每个通道：全量 7,049 个通道
**86 ms/次**，会压过其它所有采样器之和。按组名+通道名过滤到十几个通道后是 **1.65 ms**。

**2. CF 所有权必须显式。** `IOReportCopyAllChannels` / `CreateSamples` 遵循 Core Foundation
的 Create 规则返回 **+1**，而 `CFArrayGetValueAtIndex` 返回 **+0**。把前者当 +0 会让样本
字典悬空，把后者当 +1 会过度释放 —— 两种都是**段错误**，不是泄漏。

**3. 跨代命名又变了一次**（和温度传感器同一类问题）：

| | M1 | M5 |
|---|---|---|
| 能量子组 | `PMP / Energy Counters` | `PMP / Energy` |
| GPU 块名 | `GPU` | `AGX` |
| 解码器块名 | `VDEC` | `AVD` |
| 解码器能耗单位 | `mJ` | `events`（恒为 0） |
| 解码器流量通道 | 出现在样本里 | **订阅成功但从不出现** |

所以匹配按**名字族**做，并且**只有单位确实是 `mJ` 的通道才当能耗处理** ——
否则 M5 上那个恒为 0 的 `events` 通道会算出 `-2.5e16 W` 这种垃圾值。

**最关键的一条**：M5 上这些通道「订阅得到、但采样时永不出现」。如果就此显示"空闲"，
那是一个**假阴性** —— 比承认不知道更糟。所以 `decoderReporting` 初值为 false，
**只有真的在样本里见到解码通道才置真**。M1 空闲时通道也在样本里（值为 0），
所以能立刻区分「安静」和「没接线」：

| | 空闲 | 硬解中 |
|---|---|---|
| M1 | `媒体引擎 空闲` | `媒体引擎 硬解中 14.5 GB/s` |
| M5 | `媒体引擎 不可读` | `媒体引擎 不可读` |

M5 上确认过解码真的在跑（`VTDecoderXPCService` 35% CPU），所以"不可读"是如实陈述，
不是探测失败。

另外，M5 上 `IOReportCreateSamples` 即使只订阅 5 个通道也稳定要 ~10 ms/次（不是 1.65 ms），
而这些通道永远给不出可用读数。所以采样器在确认"没有 `mJ` 能量通道、连续两次 delta 也没有解码通道"
后会休眠 60 秒再重试一次：M5 上前几次之后成本趋近于零，M1 上首个 delta 就能看到解码通道，不受影响。

---

## P 核 / E 核的区分

Apple Silicon 上两类核心的含义完全不同：E 核在忙是后台任务被廉价吸收，同样的负载落在
P 核上才是真正耗电、吹风扇的原因。所以面板把两者分组、用不同色系画：

```
      每核心 P ████ 100%   E ▅▄▅▄ 59%
              └ 蓝色        └ 绿色
```

菜单栏面板里是一组小柱：P 组（蓝）与 E 组（青）之间留间隔，每根柱子下方标 `P0`…/`E0`…，
鼠标悬停显示对应的逻辑 CPU 编号和精确占用；组尾显示该组的平均占用。柱高和填充不透明度
表达负载，色相专门用来区分核心类型 —— 两件事不抢同一个视觉通道。核心跑满（≥85%）时
额外套一圈红框，保留告警信号。

### 映射是怎么确定的

内核只给出**数量**，不给出**哪个编号属于哪一类**：

```
hw.nperflevel0.name = Performance   hw.perflevel0.logicalcpu = 4
hw.nperflevel1.name = Efficiency    hw.perflevel1.logicalcpu = 4
```

`ioreg` 里也只有 `cpu0`…`cpu7`，没有类别标记。所以映射是**实测**出来的 —— 用不同 QoS
把线程钉在特定核心簇上，看哪些编号的 tick 在涨：

| 机器 | 4 线程 `background` QoS | 4 线程 `userInteractive` QoS |
|---|---|---|
| M1（4E+4P，8 逻辑核） | CPU **0,1,2,3** 各 22% | CPU **4,5,6,7** 各 20% |
| M5（6E+4P，10 逻辑核） | CPU **0,1,2,3,4,5** 各 16% | CPU **6,7,8,9** 各 21% |

结论：**E 核占低编号，P 核占高编号**，两代一致。

运行时不做这种探测 —— 那意味着启动时把所有核心跑满几秒，对一个专门观察功耗的工具
来说不可接受。所以约定写死在 `CoreTopology.classes` 里，并用数量校验兜底：如果两个簇
的核数加起来不等于逻辑核数（Intel Mac、或将来 Apple 改了布局），**整体降级为"未分类"
而不是按猜测上色**。有测试覆盖这个降级路径。

---

## 精度验证：与 macOS 自带工具对比

macOS 本身就带了一整套监控工具，其中几个正好是 SysPeek 各指标的独立基准：

| SysPeek 指标 | macOS 自带工具 | 可比性 |
|---|---|---|
| 内存分项 | `vm_stat` | 同一组 Mach 计数器 |
| 内存（top 口径） | `top` 的 `PhysMem` 行 | 同一组计数器，算法不同 |
| 进程内存 | `footprint` | **同一个 `phys_footprint` 计数器，精确可比** |
| CPU / 进程 CPU | `top` | 同时采样 |
| 磁盘吞吐 | `iostat` | 同时采样（iostat 分辨率仅 10 KB/s） |
| 网络吞吐 | `netstat -ib` | 同时采样（累计量差分） |
| GPU | `ioreg -c IOAccelerator` | 同一属性 |
| 电池 | `pmset -g batt`、`system_profiler SPPowerDataType` | 同一数据源 |
| 温度 / 风扇 / 功耗 | `powermetrics` | **需要 root** |

```bash
python3 scripts/verify-accuracy.py                   # 验证本机 dist/syspeek
python3 scripts/verify-accuracy.py --syspeek ~/bin/syspeek
```

输出里三种标记：`✓` 精确判定、`ℹ` 易变计数器（仅供参照）、`~` 环境限制。

### 一个必须说清楚的测量陷阱

**`vm_stat` 的页计数器不能逐点对比。** 实测：

| 计数器 | M1（8 GB，3.5 GB swap，正在换页） | M5（16 GB，空闲） |
|---|---|---|
| `Pages free` | 0.5 秒内从 4,823 摆到 8,422 页（**59 MB**） | 抖动 6 MB |
| `Pages occupied by compressor` | 数秒内摆动 **95 MB** | 抖动 **0.0 MB** |
| `wired` | 2.5 秒内跨 **314 MB** | 抖动 0.3 MB |

两个独立进程永远不可能在同一瞬间读到这些值。所以验证脚本对它们只报偏差、不判失败 ——
**逐点要求相等等于在考核机器，而不是在考核 SysPeek**。M5 那列（抖动 0.0–18 MB）恰好
反证了 M1 的噪声来自换页，而不是来自读数。

真正硬的判定放在没有时序成分的地方：`total` 与 `hw.memsize`、`swap`、
`pageSize` 与 `hw.pagesize`、各分项之和与物理内存的比值，以及 GPU / 电池 /
`footprint` 这三个同源对比。

### 验证过程中确实发现并修掉的一处

对比 `top` 时发现它的 `PhysMem: N used` 比 SysPeek 的 `used` 大 1 GB 以上。
查下来是**两套口径**而不是错误：

```
top         used = active + inactive + wired + compressor   （把文件缓存算作已用）
活动监视器   used = app + wired + compressed                 （缓存单列为 Cached Files）
```

实测 `active+inactive+wired+compressor` 与 `top` 的差值只有 **1 MB**，确认了模型。
于是新增 `usedIncludingCached` 字段并同时展示两个数，避免用户拿 `top` 对照时
以为 SysPeek 算错了。

---

## 移植到另一台 Mac

用通用二进制 + 一个命令。不需要在目标机上装 Xcode —— 编译在本机完成。

```bash
# 目标机需已开启「远程登录」(系统设置 → 通用 → 共享 → 远程登录)
./scripts/deploy-remote.sh 你的用户名@192.168.1.100 --install
```

脚本会依次做：

1. 检查目标机（macOS 版本 ≥ 14、架构 arm64/x86_64、主机名）
2. 构建 **通用二进制**（`arm64 + x86_64`），所以不用管目标机是 Intel 还是 Apple Silicon
3. 用 `tar` 经 SSH 传输到远端暂存目录
4. **原子替换**安装：先 `cp` 到 `.new`，再 `rm -rf` 旧的、`mv` 新的就位
5. 清除 quarantine 扩展属性，重新校验代码签名
6. 启动并确认进程存活

产物位置（`--install` 时会登记登录项）：

| | 路径 |
|---|---|
| App | `~/Applications/SysPeek.app`（`--install` 时为 `/Applications/SysPeek.app`） |
| CLI | `~/bin/syspeek` |

### 两个容易踩的坑

**1. 必须原子替换，不能原地覆盖。**
内核按 vnode 缓存代码签名状态。直接 `cp` 覆盖已存在的二进制，内容变了但缓存是旧的，
下次启动会被 taskgated 直接杀掉：

```
SIGKILL (Code Signature Invalid)
Taskgated Invalid Signature  (CODESIGNING namespace)
```

`deploy-remote.sh` 和 `build-app.sh` 都做了 `rm` + 新建（换 inode），并在安装后
用 `codesign --verify --strict` 复核，失败就报错退出而不是留下一个一启动就死的二进制。

**2. 用 `tar` 而不是 `rsync`。**
macOS 15 起系统自带的 `rsync` 换成了 openrsync，参数行为与 rsync(1) 有差异，
跨机器用同一份脚本会踩雷。`tar` 精确保留文件内容与权限，代码签名（嵌在 Mach-O 里 +
bundle 的 `_CodeSignature/`）因此完整保留。

### 不装脚本的手动方式

```bash
# 本机
./scripts/build-app.sh --universal
tar czf - -C dist SysPeek.app syspeek | ssh 用户@192.168.1.100 'tar xzf - -C ~'
```

然后在目标机上把 `SysPeek.app` 拖进「应用程序」并双击；CLI 记得 `chmod +x`。

### 目标机需要 root 才能看全进程

远端跑 `sudo ~/bin/syspeek -o` 才能读到 WindowServer、kernel_task 等
属于其他用户的进程，原因见上面的「已知限制 1」。

---

## 后续可以做的

- **特权辅助进程**（`SMJobBless` / launchd privileged helper），一次授权后完整采集系统进程。
- **IOReport 订阅**，用一条通道订阅同时拿到 CPU/GPU/磁盘/网络/能耗，替代当前的逐项轮询。
- **历史持久化**与进程级长期能耗归因。
- **告警**：CPU 持续高占用、内存压力、电池健康下降。
- **风扇曲线 / 温控**（需要写 SMC，风险更高）。

---

## 许可证

[MIT](LICENSE)
