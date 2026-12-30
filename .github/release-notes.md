## SysPeek

高性能 macOS 资源监控：菜单栏 App + 命令行。零子进程、纯 Mach / BSD / IOKit 系统调用采样。

- CPU（区分 P 核 / E 核）、内存（活动监视器与 top 两套口径）、GPU、媒体引擎硬解状态、磁盘、网络、电池、温度 / 风扇
- 进程 Top 榜：CPU / 内存 / 磁盘 / 能耗 / 唤醒
- 57 项测试，以及一套与 macOS 自带工具（vm_stat / top / footprint / iostat / netstat / ioreg / pmset）的精度交叉验证

### 下载

- `SysPeek-<版本>-macos-universal.zip`：通用二进制（arm64 + x86_64），内含 `SysPeek.app` 和命令行工具 `syspeek`
- `SHA256SUMS`：校验和

### 安装

解压后把 `SysPeek.app` 拖进「应用程序」，双击启动，菜单栏右上角会出现图标。

命令行工具 `syspeek` 可放入 PATH 使用。

**系统要求**：macOS 14 及以上。

> 本构建为 ad-hoc 签名、未做 Apple 公证。首次打开如被 Gatekeeper 拦截：右键 → 打开；或执行
> `xattr -dr com.apple.quarantine /Applications/SysPeek.app`

### 从源码构建

需要 Xcode 16+ / Swift 6：

```sh
swift test
./scripts/build-app.sh --universal --run
```
