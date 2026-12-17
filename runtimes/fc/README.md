# Firecracker 源码调试与 Guest 实验环境

开发结构：macOS → Ubuntu Linux Host → KVM → Firecracker → Ubuntu Guest。Guest 支持 **LiquidMetal Agent、无 Agent 串口、无 Agent SSH** 三种控制方式，默认保留 LiquidMetal。TAP/NAT 提供外网，普通 `/etc/resolv.conf` 提供 DNS。

默认 Host 是 **Ubuntu 24.04 ARM64**，Apple Container machine 名为 `fc-ubuntu`；Alpine Host 仍然兼容。Guest 当前要求 Ubuntu/systemd。Host 的 home-mount 必须允许访问此仓库。`doctor` 实际调用 `KVM_CREATE_VM`，检查嵌套虚拟化是否可用。

## 快速开始

下面覆盖首次准备和启动，按实际缺少的条件执行。已有可用 Host、依赖和构建产物时，日常只需 `./dev.sh run`。VSCode Launch 的 F5 会自动构建并启动，无需提前手工执行 `build` 或 `run`。

```bash
cd kernel-debug-config/runtimes/fc
./dev.sh host-create      # macOS 首次没有 Host 时创建；已有 Host 或原生 Linux 可跳过
# ./dev.sh import         # 可选：设置 ARTIFACT_MACHINE 后迁移旧 machine 的基础镜像
./dev.sh setup            # 缺少 Host 依赖时安装，通常只需首次执行
./dev.sh build            # 首次构建或源码修改后执行；VSCode F5 会自动执行
./dev.sh run
```

默认 Guest 内核固定为 **Linux 6.18.68 LTS**。已有 Host 升级时先执行一次 `./dev.sh setup` 安装内核编译依赖。`build`、`prepare` 和 `run` 缺少默认内核时会自动构建；缺少 Ubuntu 根盘及其基础镜像时会下载 SquashFS。LiquidMetal 模式需要另外备好 Agent 二进制；串口和 SSH 模式不依赖 Agent。

另一个终端：

```bash
cd kernel-debug-config/runtimes/fc
./dev.sh check
./dev.sh exec uname -a
./dev.sh exec cat /etc/resolv.conf
./dev.sh exec sh -c 'echo hello; id'
./dev.sh api GET /machine-config
./dev.sh stop
```

在原启动终端按 Ctrl+C 也可以停止。运行镜像会在下次启动时重新复制；需要保留的 Guest 文件请先用 `vsock-connect get` 导出。

Linux 原生 Host 先安装 Bash，跳过 `host-create` / `import`，在本目录以 root 执行 `setup`、`build`、`run`。`setup` 分别使用 `apk` 和 `apt-get` 安装依赖。源码默认取同级的 `firecracker` 和 `guest-agent` 仓库；设置 `FC_SOURCE`、`AGENT_SOURCE` 可修改。

## Guest 控制模式

模式可以写入 `.env` 的 `GUEST_MODE`，或在命令行使用 `--mode` 明确选择。默认 `liquidmetal`；三种模式使用同一套 FC 构建、KVM、网络与 VSCode GDB 通道。

| 模式 | Guest 中的配置 | 交互方式 | 需要 LiquidMetal 二进制 |
| --- | --- | --- | --- |
| `liquidmetal` | 启用 guest-agent 和 virtio-vsock | `dev.sh exec`、`dev.sh check` | 是 |
| `serial` | 启用 ARM64 串口 root 自动登录，不启用 Agent 或 vsock | `dev.sh console` | 否 |
| `ssh` | 独立 sshd 服务、专用密钥认证，不启用 Agent 或 vsock | `dev.sh ssh`、`dev.sh exec`、`dev.sh check` | 否 |

三种模式都支持 `dev.sh console` 查看启动日志。串口和 SSH 模式仍使用 Ubuntu/systemd rootfs；串口需要 `agetty` 与 `serial-getty@.service`，SSH 需要镜像内已安装 `openssh-server`。默认使用的 Firecracker CI Ubuntu 基础镜像包含这些组件；自定义镜像缺少组件时，准备阶段会明确报错。

### 无 Agent 串口

```bash
# 终端 1，在 runtimes/fc/ 中执行
./dev.sh --mode serial run

# 终端 2
./dev.sh console
```

启动器不等待 Agent，Guest 启动后自动进入 root shell。串口终端可直接执行 `uname -a`、`ip route` 等命令；按 **Ctrl+]** 断开串口，VM 继续运行。`dev.sh stop` 停止本环境实例。串口模式没有命令 RPC，`dev.sh exec/check` 会提示改用串口。

Firecracker 的 ARM64 UART 使用 `ttyS0`，启动参数和 getty 均绑定该设备。串口通过 Linux PTY 和本地 Unix socket 双向连接，启动日志始终保存在 `WORKDIR/console.log`；重新连接会回放最近的串口输出，一次连接一个终端。该自动登录配置用于本机开发镜像。

### 无 Agent SSH

```bash
./dev.sh setup                    # 已有 Host 也执行一次，以安装 openssh-client
./dev.sh --mode ssh run           # 保持此终端运行，等待 SSH 就绪

# 另一终端
./dev.sh ssh                      # 进入交互式 Guest shell
./dev.sh ssh uname -a
./dev.sh exec sh -c 'echo hello; id'
./dev.sh check
```

SSH 通过 Ubuntu Host 的 TAP 直连 Guest，默认端口 `22`，必须启用 `ENABLE_NETWORK=1`。不需要在 macOS 开放端口或安装 sshd。启动器在 Linux 的 `WORKDIR/ssh/` 创建客户端密钥和 Guest 主机密钥，只把客户端公钥与 Guest 主机密钥注入新镜像；客户端严格校验固定的 Guest 主机公钥，不读取个人 SSH 配置或 SSH Agent。Guest 的专用服务只允许 root 公钥登录，禁用密码和键盘交互认证。

可通过 `SSH_PORT` 调整端口，或用 `SSH_IDENTITY` 指定 Linux Host 可见的专用、无口令密钥。密钥、known_hosts 和镜像均属于本地运行产物，分享配置时不要打包它们。模式切换无需删除个人 `known_hosts`。

`exec/check/ssh` 会读取当前会话的模式、地址、端口和密钥路径，因此另一终端不需要重复输入 `--mode ssh`。同一 `WORKDIR` 一次运行一个模式；切换时先停止当前调试或 VM，再启动新模式。

### 保留 LiquidMetal

```bash
./dev.sh run                      # 默认仍是 liquidmetal，除非 .env 修改了模式
./dev.sh --mode liquidmetal run   # 明确选择原有 Agent/vsock 方式
./dev.sh exec uname -a
```

LiquidMetal 模式保留原有就绪探测、Guest 命令执行和网络检查；只有这一模式检查、注入和启动 `guest-agent`，并在 FC JSON 中配置 vsock。

## Firecracker 源码断点

`build` 读取 Firecracker 源码中的 `rust-toolchain.toml`，构建 Linux ARM64 musl 静态二进制，开发配置保留完整调试符号、关闭优化，并启用 Guest GDB feature。Linux Rust 工具链和 Cargo 缓存放在 `WORKDIR`，不复用 macOS 的 `.cargo` 或 `target`。

### VM 启动路径断点

选择 VSCode 配置 **FC: Boot microVM (Ubuntu Host)** 并按 F5。配置会在 Ubuntu Host 构建并启动 Firecracker，先停在 `firecracker::main`；再按 F5，会在 `firecracker-source/src/vmm/src/builder.rs` 的 `vmm::builder::build_and_boot_microvm` 停住。此时可检查 `vm_resources`、单步进入 `build_microvm_for_boot`，或继续到 `resume_vm()`，观察 vCPU 从暂停状态进入运行状态。当前绑定的 Firecracker 构建已包含该符号。此断点属于 **Firecracker 进程的 VMM 启动**；若要在 Guest Linux 内核入口暂停，使用下文的 `guest-debug` / `guest-gdb`。

函数入口的首条指令属于 `debug!` 宏时，GDB 可能先显示 `logger/mod.rs`；调用栈顶部若仍是 `vmm::builder::build_and_boot_microvm`，说明 boot 断点已命中。单步越过日志宏即可回到 `builder.rs` 的函数体。

调试链路为 VSCode C/C++ 扩展 → `gdb-pipe.sh` → Apple Container 标准输入输出 → Ubuntu Host 的 GDB → Firecracker 进程。与 gVisor Sentry 的 Delve DAP Attach 不同，这里由 GDB 启动被调试进程，入口和 VM 启动断点在运行前安装，无需先查询 PID。已有运行实例的 Attach 入口只能观察附加后的代码，可能错过早期启动路径。

```bash
./dev.sh debug
```

GDB 自动停在 `firecracker::main`。然后可以：

```gdb
bt
list
next
continue
```

### 在 VSCode 中“从文件打开工作区”

`.code-workspace` 文件记录需要一起打开的目录和工作区设置。通过“从文件打开工作区”加载后，VSCode 会同时显示调试配置与 Firecracker 源码，并加载配置目录中的调试选项。

先在本配置仓库根目录绑定已经 clone 的 Firecracker 源码：

```bash
./runtimes/fc/dev.sh bind /path/to/firecracker
```

然后在 VSCode 中操作：

1. 选择菜单 **文件（File）→ 从文件打开工作区（Open Workspace from File…）**。
2. 选择本仓库中的 `runtimes/fc/output/debug.local.code-workspace`。
3. 确认左侧资源管理器出现两个目录：`fc-debug` 是调试脚本和配置，`firecracker-source` 是绑定的 Firecracker 源码。断点设置在 `firecracker-source` 中。
4. 安装建议的 **C/C++** 扩展，在“运行和调试”中选择下方相应配置，再按 F5。

三种 Launch 配置均会先执行 `FC: Build`，在 Ubuntu Host 增量编译成功后启动调试，并停在 `firecracker::main`：

| VSCode 配置 | Guest 模式 |
| --- | --- |
| `FC: Launch on Ubuntu Host (macOS)` | 明确使用原有 LiquidMetal Agent 模式 |
| `FC: Serial without Agent (Ubuntu Host)` | 无 Agent 串口模式 |
| `FC: SSH without Agent (Ubuntu Host)` | 无 Agent SSH 模式 |

这些 Launch 项明确选择模式，优先于 `.env` 中的 `GUEST_MODE`。在 FC 入口断点处按 F5 继续，Guest 才会启动。串口模式随后运行任务 **FC: Guest serial console**；SSH 模式在 Guest 启动完成后运行 **FC: Guest SSH shell**，或在终端执行 `./dev.sh ssh`。Guest 串口输入输出放在独立终端，Debug Console 用于 GDB 调试。修改源码后停止当前会话，再 F5 重新构建。

macOS 也可以从本配置仓库根目录用终端打开同一个工作区：

```bash
open -a "Visual Studio Code" \
  runtimes/fc/output/debug.local.code-workspace
```

生成的工作区保存在被 Git 忽略的 `output/` 中；更换源码目录后重新执行 `bind`，再打开生成的工作区。若采用默认的同级源码目录布局，也可以通过上述菜单打开 `runtimes/fc/firecracker.code-workspace`。

两种调试方式：

1. **从入口启动**：完成首次 Host/Guest 准备和 `./dev.sh setup` 后，选择 `FC: Launch on Ubuntu Host (macOS)` 并按 F5。`preLaunchTask: "FC: Build"` 自动在 Ubuntu Host 编译 FC；成功后调试器准备磁盘、TAP/NAT，再启动 FC，停在 `firecracker::main`。继续后启动 Guest；停止调试会清理本次网络资源。
2. **连接运行中的实例**：先运行 `./dev.sh run`，选择 `FC: Remote attach to Ubuntu Host (macOS)`，输入启动输出中的 **Linux Firecracker PID**。Linux 原生环境使用 `FC: Attach locally (Linux)`。

F5 的执行链路：VSCode → `FC: Build` task → `./dev.sh build` → `container machine run -n fc-ubuntu` → Ubuntu 中的 Cargo → `bin/firecracker-debug` → Linux GDB。源码由 home-mount 共享，编译器与构建缓存位于 Ubuntu 的 `WORKDIR`，macOS 不运行 Cargo。machine 名可通过 `.env` 的 `MACHINE` 修改。

修改源码后保存文件，停止当前会话，再按 F5，任务会执行增量构建。构建输出见 VSCode 的任务终端；失败时先修复错误，避免选择“仍然调试”继续使用旧二进制。Attach 不执行构建，以保留运行中进程对应的符号。命令行的 `./dev.sh debug` 仍使用已有产物，需要时先手动执行 `./dev.sh build`。

`gdb-pipe.sh` 根据同一份 `config.sh` / `.env` 选择 machine，使用 Apple Container 的标准输入输出连接 Ubuntu GDB，不需要 SSH 服务、SSH Key 或 GDB TCP 监听端口。它实现 VSCode C/C++ 扩展的 [pipeTransport](https://code.visualstudio.com/docs/cpp/pipe-transport)。如果修改 `WORKDIR`，同步更新 Launch 配置中的两个 `/var/tmp/fc-debug-config` 路径。

同一个管道脚本有两类调用：启动 `gdb-host.sh --interpreter=mi` 的持续 GDB/MI 主通道，以及运行中设置断点或点击“暂停”时执行的 `kill -5 <FC_PID>` 等一次性辅助控制命令。只有主通道开启 `--interactive`；辅助命令的标准输入连接 `/dev/null`，避免抢读 VSCode 的调试协议，造成界面显示运行而 FC 实际暂停。两段协议、故障原因和验证步骤见[公共 GDB 管道说明](../common/README.md#gdb-主通道与辅助控制命令)。

查找具体位置时，先看 [`runtimes/fc/.vscode/launch.json`](.vscode/launch.json) 的 `pipeTransport`（执行通道）和 `setupCommands`（GDB 初始化）。`kill -5 <FC_PID>` 由 C/C++ 扩展的 MIEngine 自动生成，再经 [`gdb-pipe.sh`](gdb-pipe.sh) 转交 Linux；输入隔离规则位于 [`runtimes/common/mi-pipe.sh`](../common/mi-pipe.sh)。命令生成的上游源码位置、CH/Kata 对应文件及完整调用链见[配置项与实现路径](../common/README.md#配置项自动命令与实现路径)。

配置明确指定 ARM64，并让 GDB 传递 musl 的 `SIGRTMIN`（`SIG35`）。Firecracker 用这个信号唤醒 vCPU；如果 GDB 报 `Real-time event 35` 并暂停，Guest 会一起停止运行。

三种 Launch 配置均将 `unknownBreakpointHandling` 设为 `stop`，让 GDB 预设的 `firecracker::main` 入口断点显示为普通暂停，避免被 C/C++ 调试适配器标成“出现异常”。

停在 `main` 时 API 尚未创建，先按 F5 继续，再执行 `./dev.sh api GET /machine-config`。调试会话结束后需重新 Launch；命令行启动则等待 `./dev.sh run` 输出 Guest 就绪。API 命令通过 `WORKDIR/api.socket` 连接 FC，curl 错误中的 `localhost port 80` 来自 HTTP 请求地址，不表示需要开放 TCP 80 端口。若在 API 处理过程中命中断点，请求会等待继续运行后返回。

调试器运行在 Linux 中，源文件通过相同绝对路径共享到 macOS。GDB 控制的是用户态 VMM 进程。当前上游源码的 debug 构建会嵌入空 seccomp policy，这套配置用于本机开发实验。当前源码还要求 libseccomp 2.6.1，`build` 会按官方发布的 SHA256 校验并编译它，避免 Ubuntu 24.04 自带 2.5.x 缺少接口的问题。

### virtio-blk 设备请求断点

这条路径调试 Firecracker 宿主侧的 virtio 设备实现，不调试 Guest Linux 的 virtio 驱动。按上文打开 `runtimes/fc/output/debug.local.code-workspace`，选择 **FC: Serial without Agent (Ubuntu Host)** 并按 F5。`FC: Build` 会先编译带符号的 Firecracker；停在 `firecracker::main` 后按 F5 让 Guest 启动。此时不要另行执行 `./dev.sh run`，因为两者使用同一个 `WORKDIR`。

Guest 启动后，在 `fc-debug` 终端执行 `./dev.sh console`。等串口进入 Guest shell 后，再在 `firecracker-source` 的下列位置设置断点，以免启动过程读取根盘时反复停住：

| 位置 | 观察内容 |
| --- | --- |
| `src/vmm/src/devices/virtio/block/virtio/worker.rs` 的 `BlockWorker::process_queue` | 从 virtqueue 取出描述符链；观察 `head.index`、队列长度和 `add_used` |
| `src/vmm/src/devices/virtio/block/virtio/request.rs` 的 `Request::parse` | 从描述符链解析请求类型、sector 和数据缓冲区 |
| 同一文件的 `Request::process` | 执行块设备请求并处理完成结果 |

在 **Guest 串口**运行一次直接读盘，触发上述断点：

```bash
dd if=/dev/vda of=/dev/null bs=4096 count=16 iflag=direct
```

断点暂停 Firecracker 时，Guest 的 `dd` 会等待；在 VSCode 中继续执行后才会完成。可沿着 `process_queue` → `Request::parse` → `Request::process` → `add_used` 跟踪一次请求。若只想观察指定的读盘请求，可在 Guest 启动完成后再启用断点。

想看 Guest 如何通知设备，可查看 `src/vmm/src/device_manager/mmio.rs` 的 `register_mmio_virtio`：它把队列通知地址注册为 KVM `ioeventfd`。正常请求通知由 KVM 转给 eventfd，不一定进入普通的 MMIO 寄存器写处理函数；因此从 `process_queue` 入手更容易命中。调试 Guest 内核的 `virtio_blk` 驱动则使用下文的 `guest-debug` / `guest-gdb`，并提供与启动内核匹配的带符号 `vmlinux`。

### macOS 上的 rust-analyzer 后台构建错误

若 rust-analyzer 日志出现 `aarch64-apple-darwin`、`ld: library 'seccomp' not found` 或 `linux/userfaultfd.h file not found`，说明编辑器在 macOS 上执行了 Cargo 构建脚本。这条后台分析链路与 F5 的 Ubuntu Host 构建任务相互独立；Firecracker 的 Linux 依赖需要在 Linux 中构建。

FC 的公开工作区模板默认采用“macOS 源码解析、Ubuntu 编译”的配置：

| 工作区设置 | 值 | 用途 |
| --- | --- | --- |
| `rust-analyzer.cargo.target` | `aarch64-unknown-linux-musl` | 按 Linux 目标解析条件编译 |
| `rust-analyzer.cargo.buildScripts.enable` | `false` | 关闭本地构建脚本执行 |
| `rust-analyzer.procMacro.enable` | `false` | 关闭需要编译和加载动态库的过程宏支持；单独关闭构建脚本仍可能被过程宏支持重新启用 |
| `rust-analyzer.checkOnSave` | `false` | 关闭本地保存时的 Cargo 检查 |

这些设置放在 [`firecracker.code-workspace`](firecracker.code-workspace) 的 `settings` 中，`dev.sh bind` 生成的本地工作区也会继承它们。多根工作区中，仅修改 `fc-debug/.vscode/settings.json` 不会为另一个 `firecracker-source` 根目录设置 Cargo 分析选项，因此需要使用工作区级设置。

已有 `output/debug.local.code-workspace` 时，将表中四项加入该文件的 `settings`，或重新执行 `./dev.sh bind /path/to/firecracker`。随后在命令面板执行 **Rust Analyzer: Restart server**；若仍显示旧诊断，执行 **Developer: Reload Window**。实际编译使用 `./dev.sh build` 或 F5 Launch。

这个配置保留基础语法和源码导航；依赖构建脚本生成的代码、过程宏展开及完整类型诊断会受限。需要完整分析时，在配置好依赖的 Linux 环境中打开源码，并将上述后三项恢复为 `true`。`overly long loop turn` 是分析耗时提示，应与 Linux 依赖构建失败分别判断。

## Guest 内核构建与断点

首次构建在 Linux Host 上下载 [Linux 6.18.68](https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.68.tar.xz)，按脚本内固定的 SHA256 校验，也可以事先将同名压缩包放入本目录的 `output/guest/`。配置来自 `FC_SOURCE/resources/guest_configs/microvm-kernel-ci-aarch64-6.18.config`，请使用包含该文件的 Firecracker 源码。脚本启用 DWARF 4、4 KiB 页和内建驱动。源码、编译缓存和符号文件保存在 Host 的 `WORKDIR/linux-6.18.68/`，实测约占 4.5 GiB。

`./dev.sh guest-kernel` 可以单独构建或在修改内核源码后增量编译。该命令每次都从 Firecracker 配置重新生成 `.config`。日常 `./dev.sh build` 和 F5 复用完整的构建结果。旧的 `guest-Image` 和导入的 `guest-vmlinux` 不会覆盖默认内核。若 Host 保留了旧镜像，可通过 `KERNEL=/var/tmp/fc-debug-config/guest-Image ./dev.sh run` 临时回退。

使用带 `gdb` feature 的 Firecracker 调试 Guest，在 `runtimes/fc` 下分别执行以下命令。

```bash
# 终端 1，启动单 vCPU 并等待连接
./dev.sh guest-debug

# 终端 2，自动加载同次构建的 vmlinux
./dev.sh guest-gdb
```

```gdb
hbreak start_kernel
continue
list
p init_task.pid
x/s linux_banner
stepi
hbreak run_init_process
continue
bt 3
info args
continue
```

最后一次继续运行后，保持 GDB 连接，在另一终端执行 `./dev.sh exec uname -r` 和 `./dev.sh check`。早期启动时，GDB 回溯可能在汇编入口停止。在 `run_init_process` 可以查看 `/sbin/init` 参数和调用栈。

也可以在终端 1 启动 `guest-debug` 后，在终端 2 运行以下自动检查。它会验证版本、软硬件断点、源码位置、变量、单步和 init 参数，并在进入用户空间前断开。

```bash
./dev.sh guest-gdb -batch -x "$PWD/tests/smoke_guest.gdb"
```

断开 GDB 后 Firecracker 会开始退出。如果终端 1 仍在等待，请在终端 2 执行 `./dev.sh stop`，等终端 1 返回后再启动下一次调试。

调试自定义内核时，在第一个终端设置 `KERNEL=/path/to/Image`，在第二个终端设置 `VMLINUX=/path/to/vmlinux`。两者须来自同一次构建，路径在 Linux Host 内可见。旧版 CI 的 `guest-vmlinux` 实为原始 Image，无法提供 GDB 符号。

内核至少启用 `CONFIG_DEBUG_INFO=y`、`CONFIG_FRAME_POINTER=y`，网络/磁盘/vsock 驱动需内建，例如 `CONFIG_VIRTIO_MMIO=y`、`CONFIG_VIRTIO_BLK=y`、`CONFIG_VIRTIO_NET=y`、`CONFIG_VIRTIO_VSOCKETS=y`、`CONFIG_EXT4_FS=y`、`CONFIG_SERIAL_8250=y`、`CONFIG_SERIAL_8250_CONSOLE=y`、`CONFIG_SERIAL_OF_PLATFORM=y`。默认 `nokaslr`，Guest 调试模式使用单 vCPU。入口处页表尚未建立时先用硬件断点。

## 配置与文件

复制 `.env.example` 为 `.env` 后修改。`.env` 是本地 Bash 配置，会在 macOS 和 Linux 两侧读取；使用 `KEY=${KEY:-default}` 形式可保留命令行环境变量优先级。未设置 `.env` 时可以直接通过环境变量覆盖。

| 配置 | 默认值 | 用途 |
| --- | --- | --- |
| `MACHINE` | `fc-ubuntu` | Ubuntu Apple Container machine |
| `HOST_IMAGE` | `fc-debug-host:ubuntu24.04` | 共享 `common/host/Dockerfile` 构建的 Host 镜像 |
| `WORKDIR` | `/var/tmp/fc-debug-config` | Linux 原生磁盘上的镜像、Socket、日志、编译缓存 |
| `GUEST_MODE` | `liquidmetal` | `liquidmetal`、`serial`、`ssh`；CLI `--mode` 可明确覆盖 |
| `SSH_PORT` | `22` | Guest 专用 SSH 服务端口 |
| `SSH_IDENTITY` | `WORKDIR/ssh/id_ed25519` | Linux Host 上的专用无口令客户端密钥 |
| `EXISTING_LAB` | `runtimes/fc/output/import` 的绝对路径 | 由 `dev.sh import` 导入的基础产物 |
| `KERNEL` | `WORKDIR/linux-6.18.68/arch/arm64/boot/Image` | Guest 的原始 ARM64 内核 |
| `VMLINUX` | `WORKDIR/linux-6.18.68/vmlinux` | 默认内核对应的 ELF 调试符号 |
| `FC_BIN` | `runtimes/fc/bin/firecracker-debug` | 使用本次源码构建 |
| `TAP_DEV` | `fc-debug0` | 独立 TAP |
| `HOST_IP` / `GUEST_IP` | `172.16.51.1` / `172.16.51.2` | `/30` 子网，避开旧实例 `172.16.50.0/30` |
| `DNS_SERVER` / `DNS_SECONDARY` | `1.1.1.1` / `8.8.8.8` | 注入 Guest 的静态 DNS |
| `ENABLE_NETWORK` / `ENABLE_NAT` | `1` / `1` | TAP 网络与外网 NAT |
| `VCPUS` / `MEMORY_MIB` | `2` / `512` | Guest 资源 |

想先用已有 release 二进制启动，设置 `FC_BIN` 为 `runtimes/fc/bin/firecracker-release` 的绝对路径。该二进制由 `import` 从旧机导入，没有源码构建的调试符号，也不保证具备 Guest GDB feature。

```text
fc/
├── dev.sh                    # macOS/Linux 统一入口
├── run-firecracker.sh        # 环境检查、构建、启动、调试、验证与清理
├── inject-fc-rootfs.sh        # 离线注入 Agent、systemd 服务、网络与 DNS
├── config.sh / .env.example  # 集中配置
├── build-guest-kernel.sh     # 构建 ARM64 Image 和 vmlinux
├── artifacts.py              # 无本地缓存时下载 ARM64 Ubuntu SquashFS
├── .vscode/                  # GDB 连接配置与任务
├── gdb-pipe.sh / gdb-host.sh  # macOS → Ubuntu 的 GDB MI 管道
├── firecracker.code-workspace
└── bin/                      # 本机产物，Git 忽略
```

Host 镜像和创建脚本位于 [`../common/host/`](../common/host/README.md)，串口和 SSH 工具位于 [`../common/guest/`](../common/README.md)。`dev.sh host-create` / `host-build` 委托共享 Host 入口执行。

CLI 和 VSCode Launch 的 Guest 串口均保存在 `WORKDIR/console.log`，通过 `dev.sh console` 交互；GDB 输出在 Debug Console，准备阶段日志在 `WORKDIR/launcher.log`。`config.json` 是本次实际启动配置，`session.json` 记录当前 Guest 控制方式及连接参数。API Socket、LiquidMetal vsock Socket、Guest GDB Socket 和串口 Socket 分别是 `api.socket`、`vsock.socket`、`gdb.socket`、`console.socket`。

Ubuntu 官方基础镜像没有 `/sbin/init`，所以共享 Host 镜像通过 `common/host/Dockerfile` 安装 `systemd-sysv`，创建时通过 `--virtualization` 与 `HOST_KERNEL` 启用 KVM。默认 `HOST_KERNEL` 复用同级 `containerization/kernel/vmlinux-arm64`。新 machine 不替换已有 machine，也不改变 Apple Container 的全局默认 machine。

镜像流程：基础 `rootfs.ext4` → 按模式缓存的 `rootfs-liquidmetal.ext4` / `rootfs-serial.ext4` / `rootfs-ssh.ext4` → 每次运行的 `rootfs-run.ext4`。缓存指纹包含模式、基础镜像、注入脚本、网络与 DNS；LiquidMetal 还包含 Agent，SSH 还包含端口和密钥。模式镜像始终从基础镜像生成，不会在运行盘上反复修改。`debugfs` 写入后逐文件读回比较，并运行 `e2fsck`。替换旧的或悬空的 `resolv.conf` 符号链接，不依赖 systemd-resolved。

启动器使用 `flock`，拒绝重复启动和修改运行中的镜像。退出时只清理本次创建的 TAP、带注释的 iptables 规则及 Socket；不会清空防火墙，也不会关闭其他实例需要的全局 IPv4 forwarding。进程异常遭到 SIGKILL 时无法执行清理，先确认对应进程已退出，再处理 `WORKDIR` 的残留 Socket/TAP。

缺少根盘缓存时，从 Firecracker 官方 S3 CI 下载 Ubuntu SquashFS，使用临时文件与长度检查。启动前验证 ARM64 Image 魔数，注入后检查 ext4 文件系统。这些检查不等于签名验证。Linux Host 没有现成 Agent 时，可以在 `guest-agent` 仓库执行 `make release`，再将 Linux ARM64 两个产物复制到 `runtimes/fc/bin/guest-agent` 与 `runtimes/fc/bin/vsock-connect`。

## 参考

已验证的功能：Ubuntu 24.04.5 ARM64 Host 的 KVM 创建、带符号的 Firecracker 源码构建、VSCode C/C++ 调试适配器远程命中 `firecracker::main`（`main.rs:108`）并读取调用栈；继续运行后 Guest Agent、网关、外网和 DNS 检查全部通过。停止调试后释放镜像锁并清理本次网络资源。Linux 6.18.68 已实测 Guest GDB 断点 `start_kernel`、`do_one_initcall`、`kernel_init` 和 `run_init_process`，支持读取变量、单步和继续启动至用户空间。

新增模式已验证：不提供 Agent 二进制也能启动串口和 SSH Guest；串口 root 自动登录、双向命令与重连回放、SSH 专用密钥认证和命令参数保留均通过。VSCode C/C++ 调试适配器已分别启动两种新模式、命中 FC main 并读取调用栈，继续后串口命令可执行，SSH 的网关、外网和 DNS 检查通过，断开后清理调试进程、串口与网络资源。LiquidMetal 模式的 Guest 启动、vsock 命令和网络检查也已回归验证。

从仓库根目录运行配置及传输测试（串口测试需要允许创建本地 Unix socket）：

```bash
python3 -m unittest discover -s runtimes/common/tests -v
python3 -m unittest discover -s runtimes/fc/tests -v
```

- [Firecracker Getting Started](https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md)
- [Firecracker Guest GDB](https://github.com/firecracker-microvm/firecracker/blob/main/docs/gdb-debugging.md)
- [LiquidMetal Guest Agent](https://github.com/liquidmetal-dev/guest-agent)
