# Firecracker 与 Guest Linux 联合调试实现

[日常启停和断点速查](README.md) · [首次搭建](#首次搭建) · [vsock 收发](#验证-vsock-双向数据) · [网络收发](#验证同一组网络请求和应答) · [磁盘读取](#验证同一笔磁盘读取) · [自动复测](#自动复测) · [故障排查](#故障排查) · [配置与文件](#配置与文件)

**一次 F5 启动一台 microVM 和两个 GDB 进程。** 两个 GDB 都运行在 Ubuntu Host 上。第一个调试 Firecracker 用户态进程，第二个通过该进程内置的调试服务控制 Guest vCPU。Guest 在启动用户空间前就可以命中内核断点。LiquidMetal Agent 在系统启动后负责执行测试命令。

```text
macOS   VS Code · FC: Joint Firecracker + Guest Linux
          │
          ├─ cppdbg ① ── GDB/MI ──► Ubuntu Host 上的 GDB ①
          │                              │ 启动并控制进程
          │                              ▼
          │                         Firecracker ── KVM ── Guest Linux
          │                              ▲                 单 vCPU
          │                              │ 内置 GDB 服务
          └─ cppdbg ② ── GDB/MI ──► Ubuntu Host 上的 GDB ②
                                    通过 joint-gdb.socket 连接
```

## 从 F5 到 start_kernel

### 1. 工作区和构建

[`./dev.sh bind`](dev.sh) 调用 [bind.py](../common/bind.py)，记录本机的 `FC_SOURCE`，并根据 [工作区模板](firecracker.code-workspace) 生成 `output/debug.local.code-workspace`。三个文件夹分别对应调试配置 `fc-debug`、Firecracker 源码 `firecracker-source`、Guest 内核源码 `guest-linux`。运行任务的当前目录是 `fc-debug`。

[launch.json](.vscode/launch.json) 的 `compounds` 定义了 **FC: Joint Firecracker + Guest Linux**。它只在组合层设置一次 `preLaunchTask`。两个隐藏的子配置共享构建结果。按 [tasks.json](.vscode/tasks.json) 的依赖关系，VS Code 顺序执行以下任务。

| 任务 | 执行内容 | 生成或复用的产物 |
| --- | --- | --- |
| `FC: Build` | `./dev.sh build` 在 Ubuntu 编译 Firecracker，检查默认 Guest 内核 | `bin/firecracker-debug`、ARM64 `Image` 和同次构建的 `vmlinux` |
| `FC: Prepare Guest kernel` | `./dev.sh guest-source` 对比 `vmlinux` 的 ELF Build ID，按需刷新源码 | `output/guest/source/linux-6.18.68` |

[run-firecracker.sh](run-firecracker.sh) 的 `build_fc` 读取 Firecracker 的 `rust-toolchain.toml`，用 `cargo build --locked -p firecracker --features gdb` 构建 ARM64 musl 版本，保留调试符号并关闭开发构建优化。这里的 `gdb` 特性启用 Firecracker 内置的 Guest 调试服务。

默认内核缺少 `Image`、`vmlinux` 或完成标记 `.fc-ready` 时，`ensure_guest_kernel` 调用 [build-guest-kernel.sh](build-guest-kernel.sh)。Firecracker 启动时加载原始 `Image`，Guest GDB 从 `vmlinux` 读取符号和 DWARF 行号。内核关闭地址随机化，启动参数也带 `nokaslr`，使断点地址与运行中的内核对应。

[guest-source.sh](guest-source.sh) 在 macOS 挂载区分大小写的 APFS 稀疏镜像，以容纳 Linux 中仅大小写不同的文件。Host 的 `guest-export` 在运行锁保护下导出实际编译树中的源码。新副本解包并检查 `init/main.c` 后才替换旧目录。Guest 配置的 `sourceFileMap` 把 Host 路径 `/var/tmp/fc-debug-config/linux-6.18.68` 映射到该副本，`useForBreakpoints` 允许从编辑器的本地行号反向定位编译路径。

### 2. 并行启动两个调试器

准备任务完成后，VS Code 启动两个 `cppdbg` 会话。[gdb-pipe.sh](gdb-pipe.sh) 按 `pipeArgs` 选择模式，使用 `container machine run` 把 GDB/MI 通信送到 `fc-ubuntu`。两个会话都显式选择 LiquidMetal。

| 子配置 | 启动器分支 | 负责的资源 |
| --- | --- | --- |
| `FC Joint: Firecracker` | `--joint-vmm` → `joint-vmm` → `debug-mi` | 运行锁、磁盘、网络、串口、Firecracker 进程 |
| `FC Joint: Guest Linux` | `--joint-guest` → `joint-guest` | 等待专用 socket，启动加载内核符号的 GDB 客户端 |

VMM 分支设置 `GUEST_DEBUG=1`，在 `run_vm` 中独占 `WORKDIR/run.lock`。它准备运行盘和串口，生成 `config.json`，把 `machine-config.vcpu_count` 设为 1，把 `gdb_socket_path` 设为 `/var/tmp/fc-debug-config/joint-gdb.socket`。VMM GDB 通过 `--tty` 把 Guest 串口输出与 MI 通信分开，传递 `SIG35` 并继续运行到调试服务就绪。联合配置跳过单独调试 Firecracker 时默认设置的两个启动断点。

Guest 分支只检查 socket 文件是否出现，最多等待约 20 秒。Firecracker 的 `src/vmm/src/gdb/mod.rs` 在监听后只调用一次 `accept()`。若用实际连接探测就绪，会占用留给 GDB 的连接。独立调试 Guest 时使用另一条路径 `guest-mi`，由该启动器直接启动 Firecracker，并连接 `gdb.socket`。

### 3. 从 CPU 入口停到内核 C 源码

Firecracker 的 `src/vmm/src/builder.rs` 先让 vCPU 进入暂停状态。配置中存在 GDB socket 时，`gdb::gdb_thread` 调用 `vcpu_set_debug`，在内核入口安装初始硬件断点，等待客户端接入。ARM64 实现位于 `src/vmm/src/gdb/arch/aarch64.rs`，通过 KVM 的 `set_guest_debug` 配置断点和单步。

Guest 侧的 `customLaunchSetupCommands` 依次发送以下 GDB/MI 命令。

```text
-file-exec-and-symbols /var/tmp/fc-debug-config/linux-6.18.68/vmlinux
-target-select remote /var/tmp/fc-debug-config/joint-gdb.socket
-break-insert -h -t start_kernel
```

`-h` 指定硬件断点，`-t` 表示命中一次后删除。CPU 在早期启动时尚未建立完整的内核虚拟地址映射，硬件断点可以避免提前向内核指令地址写入补丁。随后 `launchCompleteCommand` 发送 `exec-continue`，第一次向用户展示的暂停位置是 `init/main.c` 的 `start_kernel`。本配置将用户硬件断点限制为 3 个，给入口断点预留位置。

## 验证 vsock 双向数据

按 [vsock 收发速查](README.md#virtio-vsock-收发断点)启动联合调试。等 Guest Agent 就绪后再设置断点，因为检查版本的 `./dev.sh exec uname -r` 也会使用 vsock。运行任务 **FC: Echo marker over vsock** 等同于在 `fc-debug` 终端执行以下命令。

```bash
./dev.sh exec printf FC-VSOCK-TRACE-2026
```

本次验证使用联合配置的 LiquidMetal 模式。Host 请求 Guest 执行 `printf`，Guest 将固定的 19 字节标记原样写到标准输出。通信走 virtio-vsock，无需 IP 地址或 TAP 网关。串口和 SSH 模式没有启用这个设备。

### 一次请求如何往返

[run-firecracker.sh](run-firecracker.sh) 的 `guest_exec` 启动 Host 上的 `vsock-connect`，连接 `WORKDIR/vsock.socket`，发送 `CONNECT 1024`。Firecracker 的 `unix/muxer.rs` 为本次连接分配 Host 端口。连接建立后，客户端发送 Agent 请求。以下 RX、TX 均按 **Guest 队列方向** 命名，所以 Host 发出的请求先命中 Firecracker 的 `process_rx`。

| 顺序 | 断点所在函数和语句 | 此时的数据 |
| --- | --- | --- |
| ① Firecracker RX | `process_rx` 中的 `queue.add_used(index, used_len).unwrap_or_else(\|err\| {` | 后端已把请求写入 Guest 提供的缓冲区，`commit_hdr` 已写入包头，即将更新已用描述符环 |
| ② Guest RX | `virtio_transport_rx_work` 中的 `virtio_transport_recv_pkt(&virtio_transport, skb);` | 驱动已取出并检查接收缓冲区，准备把数据交给 vsock 协议栈 |
| ③ Guest TX | `virtio_transport_send_pkt` 中的 `if (le64_to_cpu(hdr->dst_cid) == vsock->guest_cid) {` | Agent 正在回传标准输出，能在提交 TX 队列前读取标记 |
| ④ Firecracker TX | `process_tx` 中的 `self.backend.send_pkt(&self.tx_packet);` | Firecracker 已解析 TX 描述符链，准备把标记交给后端并写回 Host 连接 |

### 包头与载荷的核对方法

Firecracker 侧在 `src/vmm/src/devices/virtio/vsock/device.rs` 查看 `self.rx_packet.hdr` 或 `self.tx_packet.hdr`。Guest 侧在 `net/vmw_vsock/virtio_transport.c` 查看 `((struct virtio_vsock_hdr *)skb->head)->op`。实测接收处的局部变量 `hdr` 被编译器优化掉，从 `skb->head` 取值仍可用。把表达式末尾的 `op` 换成 `src_cid`、`dst_cid`、`src_port`、`dst_port` 和 `len` 即可比对两个方向。

| 实测断点 | 源 CID 和端口 → 目的 CID 和端口 | `op` | 数据长度 |
| --- | --- | ---: | ---: |
| Firecracker `device.rs:210` | `2:1073741831 → 3:1024` | 5 | 85 B |
| Guest `virtio_transport.c:664` | `2:1073741831 → 3:1024` | 5 | 85 B |
| Guest `virtio_transport.c:250` | `3:1024 → 2:1073741831` | 5 | 19 B |
| Firecracker `device.rs:243` | `3:1024 → 2:1073741831` | 5 | 19 B |

上表来自同一次自动复测。四处均为流式连接（类型 1）的数据包（`VIRTIO_VSOCK_OP_RW = 5`）。Host 端口由 Firecracker 动态分配，Guest 端口由 `AGENT_PORT` 指定，默认为 1024。应在同一轮检查两个端点是否原样对调。握手、流控和关闭包也会经过这些函数，因此速查页用长度筛选，再通过操作码、端点和载荷确认。

**为什么请求有时是 80 字节？** 此次 Agent 请求包含 5 字节应用层帧头和下面的 80 字节 JSON。帧头和 JSON 分两次写入流。自动复测时两者合在一个 85 字节数据包内，另一次直接运行 VS Code 任务时，帧头单独到达，两侧都在 80 字节的 JSON 处停下。两轮的标准输出数据包都是 19 字节，Host 均收到 `FC-VSOCK-TRACE-2026`。长度条件只适用于本例，流式传输的分段可能因版本和时序变化。

```json
{"version":1,"op":"exec","exec":{"cmd":"printf","args":["FC-VSOCK-TRACE-2026"]}}
```

**如何查看实际数据？** Guest 的 `skb->data` 指向载荷。回传时检查 `(int)skb->data[0]` 和 `(int)skb->data[1]`，应分别为 70 和 67，即 `F` 和 `C`。Firecracker 的 `hdr.len` 只计算载荷。RX 的 `used_len` 还包含 44 字节 VirtIO vsock 头，因此上表首次断点处为 129。TX 实测有两个 iovec，分别存放 44 字节头和 19 字节标记。

[自动测试](tests/joint/probe.js) 在四处逐字节读取缓冲区，检查完整 JSON、回传标记和 Host 收到的标准输出。读取 VMM 的 TX 缓冲区时使用当前 ARM64 构建的 Rust `Vec` 调试字段和 iovec 布局。更换工具链或驱动后，如布局或分段改变，应先检查描述符和实际长度，再调整表达式。

## 验证同一组网络请求和应答

按[网络收发速查](README.md#virtio-网络收发断点)启动联合调试。需要 `ENABLE_NETWORK=1`。测试命令经 LiquidMetal 的 vsock 发送给 Guest，随后 Guest 通过 VirtIO 网卡向 Ubuntu Host 的 TAP 网关发出一个 IPv4 ICMP Echo 请求。Host 本机应答，整个过程无需外网、DNS 或 NAT。

任务 **FC: Ping Host from Guest** 调用 `./dev.sh net-ping`。[启动脚本](run-firecracker.sh) 从运行中的 `session.json` 读取网关地址。使用默认网段时，等效命令如下。

```bash
./dev.sh exec ping -4 -n -c 1 -W 120 -s 93 -p 46434e54 172.16.51.1
```

一次只发一个请求，`-W 120` 给手动查看断点留出时间。93 字节数据加 8 字节 ICMP 头、20 字节 IPv4 头和 14 字节以太网头，得到 **135 字节**。Firecracker 和 TAP 之间还带有 12 字节的 `virtio_net_hdr_v1`，因此 VMM 两处看到 **147 字节**。这些数值针对本配置的无 VLAN、无 IPv4 选项的小包。

### 四个源码断点

Guest 两处都在 `drivers/net/virtio_net.c`。Firecracker 路径以 `src/vmm/src/devices/virtio/` 为起点。行号对应 Linux 6.18.68 和本次使用的 Firecracker 工作树，换版本时优先按语句定位。

| 顺序 | 函数与源码语句 | 断点条件 | 此时能看到什么 |
| --- | --- | --- | --- |
| ① Guest TX | `start_xmit` 的 `err = xmit_skb(sq, skb, !use_napi);` | `skb->len == 135` | 请求尚未提交给 TX virtqueue，`skb->data` 从以太网头开始 |
| ② VMM TX | `net/device.rs` 的 `write_to_mmds_or_tap`，停在 `match frame_iovec.writev_to(tap) {` | `frame_iovec.len == 147` | `process_tx` 已取出描述符。即将写入 TAP，局部变量 `headers` 已跳过 VNET 头 |
| ③ VMM RX | `iovec.rs` 的 `readv_from`，停在 `let read = usize::try_from(ret).unwrap();` | `ret == 147` | TAP 已将应答读入 Guest 提供的缓冲区。上一层调用者应为 `Net::read_from_mmds_or_tap` |
| ④ Guest RX | `virtnet_receive_done` 的 `skb->protocol = eth_type_trans(skb, dev);` | `skb->len == 135` | 驱动已构造接收 skb。此行执行前以太网头仍在，执行后数据起点会变化 |

### 如何核对包头

长度条件用于筛选候选包。每次停下后，在对应会话的“监视”中查看下表表达式。用网络字节序计算标识和序号，即高字节乘 256 再加低字节。

| 位置 | ICMP 类型表达式 | 标识的两个下标 | 序号的两个下标 |
| --- | --- | --- | --- |
| Guest TX 和 RX | `(int)skb->data[34]` | 38、39 | 40、41 |
| VMM TX | `headers[34] as u32` | 38、39 | 40、41 |
| VMM RX | `(iovs[0].iov_base as *const u8)[46] as u32` | 50、51 | 52、53 |

VMM RX 缓冲区仍含 VNET 头，所以所有下标加 12。读取前确认 `iovs[0].iov_len >= 147` 且 `ret == 147`。本次一段缓冲区就能容纳整帧。VMM TX 的 `headers` 只覆盖前 42 字节，刚好到 ICMP 序号为止。测试还在其余三处核对了时间戳之后的填充字节 `46 43 4e 54`。

**实测结果**（同一次 VS Code 联合调试，默认网段）

| 断点 | IPv4 方向 | 字节数 | ICMP 类型 | 标识 | 序号 |
| --- | --- | ---: | ---: | ---: | ---: |
| Guest `virtio_net.c:3442` | 172.16.51.2 → 172.16.51.1 | 135 | 8 | 44660 | 1 |
| Firecracker `net/device.rs:572` | 172.16.51.2 → 172.16.51.1 | 147 | 8 | 44660 | 1 |
| Firecracker `iovec.rs:416` | 172.16.51.1 → 172.16.51.2 | 147 | 0 | 44660 | 1 |
| Guest `virtio_net.c:2643` | 172.16.51.1 → 172.16.51.2 | 135 | 0 | 44660 | 1 |

四次按顺序命中，类型从请求 `8` 变为应答 `0`，源地址和目的地址对调。最后继续执行，`ping` 返回 `1 packets transmitted, 1 received, 0% packet loss`。标识随每次运行变化，只需在同一轮内相等。断点停留时间计入往返时间，测得的延迟不能代表网络性能。

## 验证同一笔磁盘读取

按[速查步骤](README.md#virtio-磁盘读请求断点)启动联合调试。Guest 就绪后可运行 `./dev.sh api GET /machine-config`，确认 `vcpu_count` 为 1，且 `gdb_socket_path` 指向联合调试的 socket。自动测试在 Guest 就绪后等待 12 秒，再预读相邻块，避免加载 `dd` 时触发过多断点。

```bash
# 设置断点前预读
./dev.sh exec dd if=/dev/vda iflag=direct of=/dev/null bs=4096 skip=123455 count=1

# 设置两个条件断点后执行，等同于任务 FC: Read 4 KiB from Guest disk
./dev.sh exec dd if=/dev/vda iflag=direct of=/dev/null bs=4096 skip=123456 count=1
```

`iflag=direct` 让读取绕过 Guest 页缓存。VirtIO 块设备以 512 字节为扇区单位，因此目标扇区为 `123456 × 4096 ÷ 512 = 987648`。两个条件断点都按这个值过滤。

1. **Guest 提交前。** Linux 的 `drivers/block/virtio_blk.c` 在 `virtblk_add_req` 中组装请求头、数据段和状态。停在 `if (vbr->sg_table.nents) {` 时，可以先读取请求字段。禁用该断点再继续，`virtqueue_add_sgs` 将描述符加入队列。
2. **队列通知。** Guest 根据需要通知设备。Firecracker 的 `src/vmm/src/device_manager/mmio.rs` 在 `register_mmio_virtio` 中为队列注册 KVM ioeventfd。队列通知可以直接触发 eventfd，所以普通 MMIO 写处理函数可能不会命中。
3. **Firecracker 解析后。** `BlockWorker::process_queue` 取出描述符链并调用 `Request::parse`。停在 `request.rate_limit(&mut rate_limiter)` 时，请求字段已经可读，尚未调用 `request.process`。
4. **返回 Guest。** 继续执行后，设备完成读取并更新已用描述符环。Guest 收到完成结果，`dd` 输出 `4096 bytes` 并以状态码 0 退出。

| 对比项 | Guest 监视表达式 | Firecracker 监视表达式 | 本次实测 |
| --- | --- | --- | --- |
| 起始扇区 | `vbr->out_hdr.sector` | `request.sector` | `987648` |
| 操作类型 | `vbr->out_hdr.type` | `request.type as u32` | `0`，读请求 |
| 数据长度 | `vbr->sg_table.sgl->length` | `request.data_len` | `4096` 字节 |

本次读取只有一个数据段。Guest 表达式读取首段长度，多段请求需要汇总各段后再与总长度对比。Rust 侧的数值是本次 GDB 对 `RequestType::In` 的显示结果。核对其他操作时请查看 `request.rs` 中从 VirtIO 类型到 Rust 枚举的转换。

## 自动复测

准备好本地工作区、默认 Guest 和 Microsoft C/C++ 扩展后，先停止手动调试，在 `runtimes/fc` 下按需执行。仅对可信源码运行。脚本为测试窗口关闭工作区信任检查，使用一次性配置和扩展目录，退出后清理。可通过 `VSCODE_BIN` 和 `CPPTOOLS_DIR` 指定 VS Code 可执行文件和扩展目录。

```bash
./tests/smoke_joint.sh vsock  # 核对四个数据断点、连接端点、请求内容和回传标记
./tests/smoke_joint.sh net    # 网络，预热邻居缓存后核对四个断点和一次 ICMP 往返
./tests/smoke_joint.sh disk   # 磁盘，核对两个断点和一次 4 KiB 读取。省略参数也运行此项
```

[测试脚本](tests/smoke_joint.sh) 打开真实 VS Code 窗口。[测试扩展](tests/joint/probe.js) 调用 `debug.startDebugging` 启动具名组合，检查 `start_kernel`、内核版本和 API 配置。它按源码语句定位断点，通过调试适配器读取栈帧和表达式，验证先后顺序、源码路径、字段值和读取结果。最后从 Guest 侧发出停止请求，收到两个会话的终止事件后输出 `PASS`。这项测试覆盖调试配置和实际 I/O，键盘映射由用户的 VS Code 设置决定。

## 暂停与退出

VMM GDB 暂停 Firecracker 时，进程内的 Guest 调试服务和设备线程也随之暂停。此时先继续 VMM，再检查 Guest。Guest 断点暂停的是 vCPU，Firecracker 仍可处理调试请求。

[公共 MI 管道](../common/mi-pipe.sh) 只向主 GDB 会话转发标准输入。Guest 的远程目标 PID 属于调试协议中的虚拟目标，不能作为 Ubuntu 进程号使用。`gdb-pipe.sh` 拒绝 Guest 会话发来的辅助 `kill` 命令，让调试适配器通过 MI 请求暂停。VMM 会话仍可向实际的 Firecracker 进程发信号。

组合配置启用 `stopAll`，从任一侧停止都会结束另一侧。VMM 启动器退出时执行 `cleanup`，回收本次串口进程、socket、TAP、NAT 和转发规则，关闭文件描述符后释放锁。构建缓存和源码副本保留供下次使用。下次启动会重新生成可写运行盘，重要数据应在停止前导出。

## 故障排查

| 现象 | 检查与处理 |
| --- | --- |
| 等待联合调试 socket 超时 | 禁用 `main` 和 `builder.rs` 的早期断点，检查任务终端和 Host 的 `WORKDIR/launcher.log`。若首次准备磁盘耗时较长，先单独执行 `./dev.sh prepare`。 |
| Guest 断点灰色或跳错文件 | 在“调用堆栈”选择 Guest 会话。检查 `guest-linux` 目录和默认 `WORKDIR`，停止后执行 `./dev.sh guest-source --refresh`。另一侧调试器可能无法识别这份源码。 |
| vsock 命令卡住或断点命中其他请求 | 检查两个会话的暂停状态，逐次继续。禁用断点后单独执行 `./dev.sh exec uname -r` 验证 Agent 已就绪。重新启用断点后只运行一次标记任务，保持标记和 `printf` 参数不变。 |
| 启动缓慢或反复停在块设备驱动 | 先禁用热路径上的断点，等待 Guest 就绪后再按目标扇区设置条件。 |
| 网络断点未命中或只有发送侧命中 | 先禁用断点，执行 `./dev.sh exec ip -4 route` 和 `./dev.sh net-ping` 确认网关可达。检查两处 135 字节和两处 147 字节的条件。若暂停时间过长导致超时，继续两侧后重发。 |
| `dd` 或 Guest 调试请求一直等待 | 先继续暂停的 Firecracker，再检查 Guest 是否停在断点。两侧都继续后，等待 I/O 完成。 |
| 提示运行锁已占用 | 先结束上一次调试或命令行实例。同一工作目录只能由一个启动器持有。 |

## 首次搭建

macOS 上使用 Apple Container 创建 Ubuntu 24.04 ARM64 Host（默认名为 `fc-ubuntu`），由它提供 KVM。Host 必须能通过共享目录访问配置仓库和 Firecracker 源码。可用 `./dev.sh doctor` 检查 `KVM_CREATE_VM` 和本地依赖。

在 macOS 上安装 VS Code 的 Microsoft **C/C++** 扩展。联合调试需要 LiquidMetal 的 Linux ARM64 版 `guest-agent` 和 `vsock-connect`。如果已有同级 `guest-agent` 仓库，可先在其中运行 `make release`，`setup` 会从其 `bin/` 导入产物。也可以把两个可执行文件直接放到本目录的 `bin/` 中。仅调试 VMM 时可选择串口或 SSH 模式，省去这两个文件。

```bash
cd kernel-debug-config/runtimes/fc
./dev.sh bind /path/to/firecracker
./dev.sh host-create      # 已有 Host 时跳过
./dev.sh setup
open -a "Visual Studio Code" output/debug.local.code-workspace
```

在 VS Code 按[速查步骤](README.md)启动。首次 F5 会构建缺少的默认内核和根盘。需要提前准备时，可在停止调试的状态下执行 `./dev.sh build`、`./dev.sh guest-source`、`./dev.sh prepare`。默认使用 Linux 6.18.68 和 Ubuntu 根盘。若已有旧 Host 的基础镜像，可设置 `ARTIFACT_MACHINE` 并执行 `./dev.sh import` 复用。

Linux 原生 Host 先安装 Bash，跳过 `host-create` / `import`，在本目录以 root 执行 `setup`、`build`、`run`。`setup` 分别使用 `apk` 和 `apt-get` 安装依赖。源码默认取同级的 `firecracker` 和 `guest-agent` 仓库。设置 `FC_SOURCE`、`AGENT_SOURCE` 可修改。

## Guest 控制模式

模式可以写入 `.env` 的 `GUEST_MODE`，或在命令行使用 `--mode` 明确选择。默认 `liquidmetal`。三种模式使用同一套 FC 构建、KVM、网络与 VS Code GDB 通道。

| 模式 | Guest 中的配置 | 交互方式 | 需要 LiquidMetal 二进制 |
| --- | --- | --- | --- |
| `liquidmetal` | 启用 guest-agent 和 virtio-vsock | `dev.sh exec`、`dev.sh check` | 是 |
| `serial` | 启用 ARM64 串口 root 自动登录，不启用 Agent 或 vsock | `dev.sh console` | 否 |
| `ssh` | 独立 sshd 服务、专用密钥认证，不启用 Agent 或 vsock | `dev.sh ssh`、`dev.sh exec`、`dev.sh check` | 否 |

三种模式都支持 `dev.sh console` 查看启动日志。串口和 SSH 模式仍使用 Ubuntu/systemd rootfs。串口需要 `agetty` 与 `serial-getty@.service`，SSH 需要镜像内已安装 `openssh-server`。默认使用的 Firecracker CI Ubuntu 基础镜像包含这些组件。自定义镜像缺少组件时，准备阶段会明确报错。

### 无 Agent 串口

```bash
# 终端 1，在 runtimes/fc/ 中执行
./dev.sh --mode serial run

# 终端 2
./dev.sh console
```

启动器不等待 Agent，Guest 启动后自动进入 root shell。串口终端可直接执行 `uname -a`、`ip route` 等命令。按 **Ctrl+]** 断开串口，VM 继续运行。`dev.sh stop` 停止本环境实例。串口模式没有命令 RPC，`dev.sh exec/check` 会提示改用串口。

Firecracker 的 ARM64 UART 使用 `ttyS0`，启动参数和 getty 均绑定该设备。串口通过 Linux PTY 和本地 Unix socket 双向连接，启动日志始终保存在 `WORKDIR/console.log`。重新连接会回放最近的串口输出，一次连接一个终端。该自动登录配置用于本机开发镜像。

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

SSH 通过 Ubuntu Host 的 TAP 直连 Guest，默认端口 `22`，必须启用 `ENABLE_NETWORK=1`。不需要在 macOS 开放端口或安装 sshd。启动器在 Linux 的 `WORKDIR/ssh/` 创建客户端密钥和 Guest 主机密钥，只把客户端公钥与 Guest 主机密钥注入新镜像。客户端严格校验固定的 Guest 主机公钥，不读取个人 SSH 配置或 SSH Agent。Guest 的专用服务只允许 root 公钥登录，禁用密码和键盘交互认证。

可通过 `SSH_PORT` 调整端口，或用 `SSH_IDENTITY` 指定 Linux Host 可见的专用、无口令密钥。密钥、known_hosts 和镜像均属于本地运行产物，分享配置时不要打包它们。模式切换无需删除个人 `known_hosts`。

`exec/check/ssh` 会读取当前会话的模式、地址、端口和密钥路径，因此另一终端不需要重复输入 `--mode ssh`。同一 `WORKDIR` 一次运行一个模式。切换时先停止当前调试或 VM，再启动新模式。

### 保留 LiquidMetal

```bash
./dev.sh run                      # 默认仍是 liquidmetal，除非 .env 修改了模式
./dev.sh --mode liquidmetal run   # 明确选择原有 Agent/vsock 方式
./dev.sh exec uname -a
```

LiquidMetal 模式保留原有就绪探测、Guest 命令执行和网络检查。只有这一模式检查、注入和启动 `guest-agent`，并在 FC JSON 中配置 vsock。

## Firecracker 源码断点

`build` 读取 Firecracker 源码中的 `rust-toolchain.toml`，构建 Linux ARM64 musl 静态二进制，开发配置保留完整调试符号、关闭优化，并启用 Guest GDB feature。Linux Rust 工具链和 Cargo 缓存放在 `WORKDIR`，不复用 macOS 的 `.cargo` 或 `target`。

### VM 启动路径断点

选择 VS Code 配置 **FC: Boot microVM (Ubuntu Host)** 并按 F5。配置会在 Ubuntu Host 构建并启动 Firecracker，先停在 `firecracker::main`。再按 F5，会在 `firecracker-source/src/vmm/src/builder.rs` 的 `vmm::builder::build_and_boot_microvm` 停住。此时可检查 `vm_resources`、单步进入 `build_microvm_for_boot`，或继续到 `resume_vm()`，观察 vCPU 从暂停状态进入运行状态。当前绑定的 Firecracker 构建已包含该符号。此断点属于 **Firecracker 进程的 VMM 启动**。若要在 Guest Linux 内核入口暂停，选择 **FC: Debug Guest Linux kernel**。

函数入口的首条指令属于 `debug!` 宏时，GDB 可能先显示 `logger/mod.rs`。调用栈顶部若仍是 `vmm::builder::build_and_boot_microvm`，说明 boot 断点已命中。单步越过日志宏即可回到 `builder.rs` 的函数体。

也可以在 `runtimes/fc` 下启动命令行 GDB。先用 `./dev.sh build` 更新调试程序。

```bash
./dev.sh debug
```

GDB 自动停在 `firecracker::main`。依次查看调用栈、列出源码、单步并继续运行。

```gdb
bt
list
next
continue
```

### 打开 VS Code 工作区

`.code-workspace` 文件记录需要一起打开的目录和工作区设置。通过“从文件打开工作区”加载后，VS Code 会同时显示调试配置、Firecracker 与 Guest 内核源码，并加载配置目录中的调试选项。

先在本配置仓库根目录绑定已经 clone 的 Firecracker 源码。

```bash
./runtimes/fc/dev.sh bind /path/to/firecracker
```

1. 选择菜单 **文件（File）→ 从文件打开工作区（Open Workspace from File…）**。
2. 选择本仓库中的 `runtimes/fc/output/debug.local.code-workspace`。
3. 在资源管理器中，`fc-debug` 包含调试配置，`firecracker-source` 包含 VMM 源码，`guest-linux` 包含 [Guest 内核源码](#在-vs-code-中调试-guest-内核)。首次执行内核调试任务后会生成源码目录。
4. 安装建议的 **C/C++** 扩展，在“运行和调试”中选择下方相应配置，再按 F5。

三种 Launch 配置均会先执行 `FC: Build`，在 Ubuntu Host 增量编译成功后启动调试，并停在 `firecracker::main`。

| VS Code 配置 | Guest 模式 |
| --- | --- |
| `FC: Launch on Ubuntu Host (macOS)` | 明确使用原有 LiquidMetal Agent 模式 |
| `FC: Serial without Agent (Ubuntu Host)` | 无 Agent 串口模式 |
| `FC: SSH without Agent (Ubuntu Host)` | 无 Agent SSH 模式 |

这些 Launch 项明确选择模式，优先于 `.env` 中的 `GUEST_MODE`。在 FC 入口断点处按 F5 继续，Guest 才会启动。串口模式随后运行任务 **FC: Guest serial console**。SSH 模式在 Guest 启动完成后运行 **FC: Guest SSH shell**，或在终端执行 `./dev.sh ssh`。Guest 串口输入输出放在独立终端，Debug Console 用于 GDB 调试。修改源码后停止当前会话，再 F5 重新构建。

macOS 也可以从本配置仓库根目录用终端打开同一个工作区。

```bash
open -a "Visual Studio Code" \
  runtimes/fc/output/debug.local.code-workspace
```

生成的工作区保存在被 Git 忽略的 `output/` 中。更换源码目录后重新执行 `bind`，再打开生成的工作区。若采用默认的同级源码目录布局，也可以通过上述菜单打开 `runtimes/fc/firecracker.code-workspace`。

### 启动与附加

从入口启动时，GDB 在进程运行之前设置断点。若想附加到已运行的实例，先运行 `./dev.sh run`，选择 **FC: Remote attach to Ubuntu Host (macOS)**，输入启动输出中的 Linux Firecracker PID。Linux 原生环境使用 **FC: Attach locally (Linux)**。附加调试只能观察连接后的执行过程。

修改源码后保存文件，停止当前会话，再按 F5，任务会执行增量构建。构建输出见 VS Code 的任务终端。失败时先修复错误，避免选择“仍然调试”继续使用旧二进制。Attach 不执行构建，以保留运行中进程对应的符号。命令行的 `./dev.sh debug` 仍使用已有产物，需要时先手动执行 `./dev.sh build`。

`gdb-pipe.sh` 根据同一份 `config.sh` / `.env` 选择 machine，使用 Apple Container 的标准输入输出连接 Ubuntu GDB，不需要 SSH 服务、SSH Key 或 GDB TCP 监听端口。它实现 VS Code C/C++ 扩展的 [pipeTransport](https://code.visualstudio.com/docs/cpp/pipe-transport)。如果修改 `WORKDIR`，同步更新 Launch 配置中的两个 `/var/tmp/fc-debug-config` 路径。

同一个管道脚本有两类调用，启动 `gdb-host.sh --interpreter=mi` 的持续 GDB/MI 主通道，以及运行中设置断点或点击“暂停”时执行的 `kill -5 <FC_PID>` 等一次性辅助控制命令。只有主通道开启 `--interactive`。辅助命令的标准输入连接 `/dev/null`，避免抢读 VS Code 的调试协议，造成界面显示运行而 FC 实际暂停。两段协议、故障原因和验证步骤见[公共 GDB 管道说明](../common/README.md#gdb-主通道与辅助控制命令)。

查找具体位置时，先看 [`runtimes/fc/.vscode/launch.json`](.vscode/launch.json) 的 `pipeTransport`（执行通道）和 `setupCommands`（GDB 初始化）。`kill -5 <FC_PID>` 由 C/C++ 扩展的 MIEngine 自动生成，再经 [`gdb-pipe.sh`](gdb-pipe.sh) 转交 Linux。输入隔离规则位于 [`runtimes/common/mi-pipe.sh`](../common/mi-pipe.sh)。命令生成的上游源码位置、CH/Kata 对应文件及完整调用链见[配置项与实现路径](../common/README.md#配置项自动命令与实现路径)。

配置明确指定 ARM64，并让 GDB 传递 musl 的 `SIGRTMIN`（`SIG35`）。Firecracker 用这个信号唤醒 vCPU。如果 GDB 报 `Real-time event 35` 并暂停，Guest 会一起停止运行。

三种 Launch 配置均将 `unknownBreakpointHandling` 设为 `stop`，让 GDB 预设的 `firecracker::main` 入口断点显示为普通暂停，避免被 C/C++ 调试适配器标成“出现异常”。

停在 `main` 时 API 尚未创建，先按 F5 继续，再执行 `./dev.sh api GET /machine-config`。调试会话结束后需重新 Launch。命令行启动则等待 `./dev.sh run` 输出 Guest 就绪。API 命令通过 `WORKDIR/api.socket` 连接 FC，curl 错误中的 `localhost port 80` 来自 HTTP 请求地址，不表示需要开放 TCP 80 端口。若在 API 处理过程中命中断点，请求会等待继续运行后返回。

调试器运行在 Linux 中，源文件通过相同绝对路径共享到 macOS。GDB 控制的是用户态 VMM 进程。当前上游源码的 debug 构建会嵌入空 seccomp policy，这套配置用于本机开发实验。当前源码还要求 libseccomp 2.6.1，`build` 会按官方发布的 SHA256 校验并编译它，避免 Ubuntu 24.04 自带 2.5.x 缺少接口的问题。

### virtio-blk 设备请求断点

只观察 Firecracker 宿主侧的 virtio 设备时，可以使用串口模式。按上文打开 `runtimes/fc/output/debug.local.code-workspace`，选择 **FC: Serial without Agent (Ubuntu Host)** 并按 F5。`FC: Build` 会先编译带符号的 Firecracker。停在 `firecracker::main` 后按 F5 让 Guest 启动。此时不要另行执行 `./dev.sh run`，因为两者使用同一个 `WORKDIR`。

Guest 启动后，在 `fc-debug` 终端执行 `./dev.sh console`。等串口进入 Guest shell 后，再在 `firecracker-source` 的下列位置设置断点，以免启动过程读取根盘时反复停住。

| 位置 | 观察内容 |
| --- | --- |
| `src/vmm/src/devices/virtio/block/virtio/worker.rs` 的 `BlockWorker::process_queue` | 从 virtqueue 取出描述符链。观察 `head.index`、队列长度和 `add_used` |
| `src/vmm/src/devices/virtio/block/virtio/request.rs` 的 `Request::parse` | 从描述符链解析请求类型、sector 和数据缓冲区 |
| 同一文件的 `Request::process` | 执行块设备请求并处理完成结果 |

在 **Guest 串口**运行一次直接读盘，触发上述断点。

```bash
dd if=/dev/vda of=/dev/null bs=4096 count=16 iflag=direct
```

断点暂停 Firecracker 时，Guest 的 `dd` 会等待。在 VS Code 中继续执行后才会完成。可沿着 `process_queue` → `Request::parse` → `Request::process` → `add_used` 跟踪一次请求。若只想观察指定的读盘请求，可在 Guest 启动完成后再启用断点。

想看 Guest 如何通知设备，可查看 `src/vmm/src/device_manager/mmio.rs` 的 `register_mmio_virtio`，它把队列通知地址注册为 KVM `ioeventfd`。正常请求通知由 KVM 转给 eventfd，不一定进入普通的 MMIO 寄存器写处理函数。因此从 `process_queue` 入手更容易命中。调试 Guest 内核的 `virtio_blk` 驱动可使用下文的 **FC: Debug Guest Linux kernel**。

### macOS 上的 rust-analyzer 后台构建错误

若 rust-analyzer 日志出现 `aarch64-apple-darwin`、`ld: library 'seccomp' not found` 或 `linux/userfaultfd.h file not found`，说明编辑器在 macOS 上执行了 Cargo 构建脚本。这条后台分析链路与 F5 的 Ubuntu Host 构建任务相互独立。Firecracker 的 Linux 依赖需要在 Linux 中构建。

FC 的公开工作区模板默认采用“macOS 源码解析、Ubuntu 编译”的配置。

| 工作区设置 | 值 | 用途 |
| --- | --- | --- |
| `rust-analyzer.cargo.target` | `aarch64-unknown-linux-musl` | 按 Linux 目标解析条件编译 |
| `rust-analyzer.cargo.buildScripts.enable` | `false` | 关闭本地构建脚本执行 |
| `rust-analyzer.procMacro.enable` | `false` | 关闭需要编译和加载动态库的过程宏支持。单独关闭构建脚本仍可能被过程宏支持重新启用 |
| `rust-analyzer.checkOnSave` | `false` | 关闭本地保存时的 Cargo 检查 |

这些设置放在 [`firecracker.code-workspace`](firecracker.code-workspace) 的 `settings` 中，`dev.sh bind` 生成的本地工作区也会继承它们。多根工作区中，仅修改 `fc-debug/.vscode/settings.json` 不会为另一个 `firecracker-source` 根目录设置 Cargo 分析选项，因此需要使用工作区级设置。

已有 `output/debug.local.code-workspace` 时，将表中四项加入该文件的 `settings`，或重新执行 `./dev.sh bind /path/to/firecracker`。随后在命令面板执行 **Rust Analyzer: Restart server**。若仍显示旧诊断，执行 **Developer: Reload Window**。实际编译使用 `./dev.sh build` 或 F5 Launch。

这个配置保留基础语法和源码导航。依赖构建脚本生成的代码、过程宏展开及完整类型诊断会受限。需要完整分析时，在配置好依赖的 Linux 环境中打开源码，并将上述后三项恢复为 `true`。`overly long loop turn` 是分析耗时提示，应与 Linux 依赖构建失败分别判断。

## 在 VS Code 中调试 Guest 内核

在 macOS 上打开 `output/debug.local.code-workspace`，安装 Microsoft **C/C++** 扩展。旧工作区可以重新执行 `./dev.sh bind /path/to/firecracker` 生成。首次使用需要完成上面的 Host 和 `setup` 步骤，并允许 VS Code 在此工作区运行任务。

1. 在“运行和调试”中选择 **FC: Debug Guest Linux kernel**，按 **F5**。任务自动构建 Firecracker、准备内核和源码、启动单 vCPU microVM，并通过 Unix socket 连接 GDB。无需另开终端启动 `guest-debug`。
2. 首次暂停在 `guest-linux/init/main.c` 的 `start_kernel`，可在“监视”中输入 `init_task.pid`，按 **F10** 单步。
3. 打开 `guest-linux/drivers/block/virtio_blk.c`，在 `virtblk_probe` 中的 `if (!vdev->config->get)` 行按 **F9**，再按 **F5**。命中后检查 `vdev->id.device`，块设备的值为 `2`。也可以在启动前给 `init/main.c` 中的 `argv_init[0] = init_filename;` 设置断点，查看 `init_filename`。
4. 按 **F5** 继续启动。默认 LiquidMetal 模式下可在 `fc-debug` 终端执行 `./dev.sh exec uname -r`。按 **Shift+F5** 停止会话，启动器随之回收本次 microVM、串口和网络资源。

此启动项使用默认 `WORKDIR=/var/tmp/fc-debug-config` 和 Linux 6.18.68 配套的 Image、vmlinux。启动早期页表尚未建立，因此使用硬件断点，给临时入口断点预留一个位置，同时最多启用 **3 个用户断点**。请把断点设在可执行的源码行上。调试 Firecracker 自身仍选择 **FC: Boot microVM (Ubuntu Host)**。

`guest-linux` 是从 Linux 实际编译树导出的只读源码副本。首次 F5 会挂载区分大小写的 APFS 稀疏镜像，后续按 vmlinux 构建 ID 复用。内核构建后可以提前运行 `./dev.sh guest-source` 准备源码，或添加 `--refresh` 强制刷新本地副本。修改内核时请在 Linux Host 的 `WORKDIR/linux-6.18.68` 中编辑，执行 `./dev.sh guest-kernel` 后重新按 F5。本地副本不会回写到 Host。启动日志在 Host 的 `WORKDIR/launcher.log`，Guest 串口日志在 `WORKDIR/console.log`。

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

复制 `.env.example` 为 `.env` 后修改。`.env` 是本地 Bash 配置，会在 macOS 和 Linux 两侧读取。使用 `KEY=${KEY:-default}` 形式可保留命令行环境变量优先级。未设置 `.env` 时可以直接通过环境变量覆盖。

| 配置 | 默认值 | 用途 |
| --- | --- | --- |
| `MACHINE` | `fc-ubuntu` | Ubuntu Apple Container machine |
| `HOST_IMAGE` | `fc-debug-host:ubuntu24.04` | 共享 `common/host/Dockerfile` 构建的 Host 镜像 |
| `WORKDIR` | `/var/tmp/fc-debug-config` | Linux 原生磁盘上的镜像、Socket、日志、编译缓存 |
| `GUEST_MODE` | `liquidmetal` | `liquidmetal`、`serial`、`ssh`。CLI `--mode` 可明确覆盖 |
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
├── guest-source.sh           # 将匹配的 Guest 源码导出到 macOS
├── tests/smoke_joint.sh      # 启动隔离的 VS Code 联合调试测试
├── tests/joint/probe.js      # 检查两次断点与请求字段
├── artifacts.py              # 无本地缓存时下载 ARM64 Ubuntu SquashFS
├── .vscode/                  # GDB 连接配置与任务
├── gdb-pipe.sh / gdb-host.sh  # macOS → Ubuntu 的 GDB MI 管道
├── firecracker.code-workspace
└── bin/                      # 本机产物，Git 忽略
```

Host 镜像和创建脚本位于 [`../common/host/`](../common/host/README.md)，串口和 SSH 工具位于 [`../common/guest/`](../common/README.md)。`dev.sh host-create` / `host-build` 委托共享 Host 入口执行。

CLI 和 VS Code Launch 的 Guest 串口均保存在 `WORKDIR/console.log`，通过 `dev.sh console` 交互。GDB 输出在 Debug Console，准备阶段日志在 `WORKDIR/launcher.log`。`config.json` 是本次实际启动配置，`session.json` 记录当前 Guest 控制方式及连接参数。API Socket、LiquidMetal vsock Socket、Guest GDB Socket 和串口 Socket 分别是 `api.socket`、`vsock.socket`、`gdb.socket`（联合调试时为 `joint-gdb.socket`）、`console.socket`。

Ubuntu 官方基础镜像没有 `/sbin/init`，所以共享 Host 镜像通过 `common/host/Dockerfile` 安装 `systemd-sysv`，创建时通过 `--virtualization` 与 `HOST_KERNEL` 启用 KVM。默认 `HOST_KERNEL` 复用同级 `containerization/kernel/vmlinux-arm64`。新 machine 不替换已有 machine，也不改变 Apple Container 的全局默认 machine。

启动器从基础盘 `rootfs.ext4` 生成按模式缓存的 `rootfs-liquidmetal.ext4`、`rootfs-serial.ext4` 或 `rootfs-ssh.ext4`，每次启动再复制为 `rootfs-run.ext4`。缓存指纹包含模式、基础镜像、注入脚本、网络与 DNS。LiquidMetal 还包含 Agent，SSH 还包含端口和密钥。模式镜像始终从基础镜像生成，不会在运行盘上反复修改。`debugfs` 写入后逐文件读回比较，并运行 `e2fsck`。替换旧的或悬空的 `resolv.conf` 符号链接，不依赖 systemd-resolved。

启动器使用 `flock`，拒绝重复启动和修改运行中的镜像。退出时只清理本次创建的 TAP、带注释的 iptables 规则及 Socket。不会清空防火墙，也不会关闭其他实例需要的全局 IPv4 forwarding。进程异常遭到 SIGKILL 时无法执行清理，先确认对应进程已退出，再处理 `WORKDIR` 的残留 Socket/TAP。

缺少根盘缓存时，从 Firecracker 官方 S3 CI 下载 Ubuntu SquashFS，使用临时文件与长度检查。启动前验证 ARM64 Image 魔数，注入后检查 ext4 文件系统。这些检查不等于签名验证。Linux Host 没有现成 Agent 时，可以在 `guest-agent` 仓库执行 `make release`，再将 Linux ARM64 两个产物复制到 `runtimes/fc/bin/guest-agent` 与 `runtimes/fc/bin/vsock-connect`。

## 其他验证与参考

在 Ubuntu 24.04.5 ARM64 Host 上，已验证 KVM 创建和带符号的 Firecracker 构建。VS Code C/C++ 调试适配器能远程命中 `firecracker::main`（`main.rs:108`）并读取调用栈。继续运行后 Guest Agent、网关、外网和 DNS 检查全部通过。停止调试后释放镜像锁并清理本次网络资源。Linux 6.18.68 已实测 Guest GDB 断点 `start_kernel`、`do_one_initcall`、`kernel_init` 和 `run_init_process`，支持读取变量、单步和继续启动至用户空间。

已验证无需 Agent 即可启动串口和 SSH Guest。串口 root 自动登录、双向命令与重连回放、SSH 专用密钥认证和命令参数保留均通过。VS Code C/C++ 调试适配器已分别启动两种新模式、命中 FC main 并读取调用栈，继续后串口命令可执行，SSH 的网关、外网和 DNS 检查通过，断开后清理调试进程、串口与网络资源。LiquidMetal 模式的 Guest 启动、vsock 命令和网络检查也已回归验证。

从仓库根目录运行配置及传输测试（串口测试需要允许创建本地 Unix socket）。

```bash
python3 -m unittest discover -s runtimes/common/tests -v
python3 -m unittest discover -s runtimes/fc/tests -v
```

- [Firecracker Getting Started](https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md)
- [Firecracker Guest GDB](https://github.com/firecracker-microvm/firecracker/blob/main/docs/gdb-debugging.md)
- [LiquidMetal Guest Agent](https://github.com/liquidmetal-dev/guest-agent)
