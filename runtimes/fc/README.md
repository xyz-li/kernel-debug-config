# Firecracker 调试速查

[首次搭建、联合调试原理与故障排查](IMPLEMENTATION.md)

## 快速开始

在 macOS 上安装 VS Code 的 Microsoft **C/C++** 扩展。以下命令在 `runtimes/fc` 下执行。已有工作区可直接打开。

```bash
./dev.sh bind /path/to/firecracker   # 首次绑定源码或更换目录时执行
open -a "Visual Studio Code" output/debug.local.code-workspace
```

在“运行和调试”中选择配置，按 **F5** 启动。无需提前执行 `./dev.sh run`。

| 调试目标 | VS Code 配置 | 自动断点 |
| --- | --- | --- |
| 同一台 microVM 的两侧 | **FC: Joint Firecracker + Guest Linux** | Guest 的 `start_kernel` |
| 仅 Guest 内核 | **FC: Debug Guest Linux kernel** | `init/main.c` 的 `start_kernel` |
| 仅 Firecracker | **FC: Boot microVM (Ubuntu Host)** | `firecracker::main`，再按 F5 到 `builder.rs` 的 `build_and_boot_microvm` |

**F9** 切换断点，**F5** 继续，**F10** 单步跳过，**F11** 单步进入。按 **Shift+F5** 停止，联合调试时两侧一起退出。

## VirtIO 网络收发断点

1. 禁用旧断点，选择 **FC: Joint Firecracker + Guest Linux**，按 **F5**。停在 `start_kernel` 后再按 **F5**。等 `./dev.sh exec uname -r` 返回 `6.18.68`。
2. 右键行号添加以下四个条件断点。Guest 文件在 `guest-linux/drivers/net/`，Firecracker 文件在 `firecracker-source/src/vmm/src/devices/virtio/`。

| 命中顺序 | 源码位置 | 条件 |
| --- | --- | --- |
| ① Guest 发请求 | `virtio_net.c:3442` · `start_xmit` | `skb->len == 135` |
| ② Firecracker 写 TAP | `net/device.rs:572` · `write_to_mmds_or_tap` | `frame_iovec.len == 147` |
| ③ Firecracker 读 TAP | `iovec.rs:416` · `readv_from` | `ret == 147` |
| ④ Guest 收应答 | `virtio_net.c:2643` · `virtnet_receive_done` | `skb->len == 135` |

3. 选择“终端 → 运行任务 → **FC: Ping Host from Guest**”，或运行 `./dev.sh net-ping`。每次命中按 **F5** 继续，最后确认 `1 received, 0% packet loss`。
4. 禁用四个断点，按 **Shift+F5** 停止。行号变化时，按[断点语句和监视表达式](IMPLEMENTATION.md#验证同一组网络请求和应答)定位。

## VirtIO 磁盘读请求断点

1. 先禁用旧的磁盘和启动断点。启动联合调试，在 `start_kernel` 按 **F5** 继续。
2. 在 `fc-debug` 终端执行 `./dev.sh exec uname -r`，等到返回 `6.18.68`。再等约 12 秒，执行一次预读。

   ```bash
   ./dev.sh exec dd if=/dev/vda iflag=direct of=/dev/null bs=4096 skip=123455 count=1
   ```
3. 右键行号，选择“添加条件断点”。先设 Firecracker，再设 Guest。

| 源码位置 | 断点所在语句 | 条件 |
| --- | --- | --- |
| `firecracker-source/src/vmm/src/devices/virtio/block/virtio/worker.rs:146` | `request.rate_limit(&mut rate_limiter)` | `request.sector == 987648` |
| `guest-linux/drivers/block/virtio_blk.c:147` | `if (vbr->sg_table.nents) {` | `vbr->out_hdr.sector == 987648` |

4. 选择“终端 → 运行任务 → **FC: Read 4 KiB from Guest disk**”。
5. Guest 先停在 `virtblk_add_req`。禁用该断点，按 **F5**，Firecracker 随后停在 `process_queue`。两侧扇区都应为 `987648`。
6. 再按 **F5**，确认终端显示 `4096 bytes`。禁用剩余的磁盘断点，按 **Shift+F5** 结束。

在“调用堆栈”中切换调试会话。Guest 最多启用 3 个用户硬件断点。Firecracker 暂停时，先继续 Firecracker，Guest 才能响应。

## 命令行启停

| 模式 | 启动 | 另一终端 |
| --- | --- | --- |
| LiquidMetal | `./dev.sh --mode liquidmetal run` | `./dev.sh exec uname -r` |
| 串口 | `./dev.sh --mode serial run` | `./dev.sh console`，按 **Ctrl+]** 断开串口 |
| SSH | `./dev.sh --mode ssh run` | `./dev.sh ssh` |

在启动终端按 **Ctrl+C**，或在另一终端执行 `./dev.sh stop`。
