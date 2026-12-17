# Kata 源码调试

默认覆盖 **Rust runtime-rs、kata-agent 和 shim-ctl**。使用 Ubuntu Linux Host 原生 GNU debug 构建，保留调试符号，关闭优化和内联影响，并把源码路径映射到 `/src/kata-containers`。无需先接入系统 containerd。

```bash
# 在本配置仓库根目录执行
./runtimes/kata/dev.sh bind /path/to/kata-containers
./runtimes/kata/dev.sh setup
```

在 VSCode 选择 **文件 → 从文件打开工作区**，打开 `runtimes/kata/output/debug.local.code-workspace`，安装 C/C++ 扩展。源码使用默认同级 `kata-containers` 目录时，也可打开 [`kata.code-workspace`](kata.code-workspace)。工作区包含 `kata-debug` 和 `kata-source`，断点设在后者。

选择 `Kata: Rust shim entry` 后 F5，会先在 Ubuntu Host 编译 runtime-rs / shim-ctl；选择 `Kata: Agent entry` 则先编译 Agent / agent-ctl。编译成功后启动 Linux GDB，自动停在对应 Rust main。入口配置使用 `--help`，便于先验证源码、符号、调用栈和单步链路。

修改源码后保存文件、停止当前会话，再按 F5 即可增量构建和调试。首次需先完成 `setup`；手工构建可执行 `dev.sh build all`，也可分别 `build runtime` / `build agent`。Attach 配置连接运行中进程，使用对应的现有二进制和符号。

`build` 读取上游 `rust-toolchain.toml`，编译用户绑定的源码，输出在 `runtimes/kata/bin/`，不替换系统安装的 Kata 二进制。需要指定已安装的工具链时，在本地 `.env` 设置 `KATA_RUST_VERSION=1.99.1`。VM 使用同一份 GNU Agent，制盘时一并打包动态加载器及依赖库。

配置的构建产物是 Rust runtime。旧的 Go runtime 位于上游 `src/runtime/`，不能把它的 Go 符号交给这里的 Rust GDB 启动配置。

## 调试真实 Agent RPC

Kata Agent 可在开发 Linux VM 中以普通进程运行，使用独立的 Unix abstract socket。选择 VSCode 的 `Kata: Standalone Agent RPC`，F5 会先编译 Agent / agent-ctl，再创建最小 OCI bundle，随后启动 GDB 并命中 main；再次 F5 继续。在另一个终端执行：

```bash
./runtimes/kata/dev.sh agent-check
```

这会调用 `Check`、`GetGuestDetails`，可在 `kata-source/src/agent/src/rpc.rs` 设置相应断点。Agent 运行在独立的 mount、UTS、IPC 和 PID namespace，开发 RPC 仍应使用专用、可丢弃的 Linux VM 和测试 bundle；它拥有该开发 VM 的 root 权限。上游的 [standalone Agent 示例](https://github.com/kata-containers/kata-containers/blob/main/src/tools/agent-ctl/README.md#run-the-tool-and-the-agent-in-the-same-environment)是这一方式的依据。

## 调试完整 VM 生命周期

在 ARM64 Ubuntu Host 上准备可写的 cgroup v2、`/dev/kvm` 和 [Firecracker 环境](../fc/README.md)。默认复用本仓库的 `runtimes/fc/bin/firecracker-debug` 与 Linux 上的 `/var/tmp/fc-debug-config/guest-Image`。也可以在 Kata 的 `.env` 设置 `KATA_FC_BIN`、`KATA_KERNEL`，均为 Linux 端绝对路径。内核需要内置 virtio-mmio、virtio-blk、virtio-vsock 和 ext4。该路径通过 hybrid vsock 通信，无需 `/dev/vhost-vsock`、virtiofsd 或 containerd。

在仓库根目录执行以下命令。已完成绑定和依赖安装时直接从 `build all` 开始。需要复现验证版本时，使用 Kata 提交 `0ae0cfe63794f8f07fe8803c32a2cc69811e42a4` 与 Rust 1.99.1。首次构建需要 Linux Host 能下载 Cargo.lock 中的依赖。

```bash
./runtimes/kata/dev.sh bind /path/to/kata-containers
./runtimes/kata/dev.sh setup
./runtimes/kata/dev.sh build all
./runtimes/kata/dev.sh guest
./runtimes/kata/dev.sh vm-check guest
./runtimes/kata/dev.sh vm
```

`guest` 使用上游 Makefile 渲染 Firecracker 配置，在 `$WORKDIR/guest` 下生成 128 MiB 的只读 Agent 系统盘和 32 MiB 的 BusyBox 容器盘。每次启动都从容器盘创建新的可写副本。配置仅在私有挂载命名空间中映射到 Kata 认可的默认路径。调试进程以 root 运行，使用专用开发机和可信源码。一次只启动一个会话。

在 VS Code 选择 **Kata: Firecracker VM lifecycle**，F5 会自动执行构建、制盘和检查，随后停在 `kata_vm::main`。可在 `kata-source/src/runtime-rs/crates/hypervisor/src/firecracker/inner_hypervisor.rs` 的 `start_vm` 设置断点，然后继续执行。Host GDB 调试到 runtime 和 Agent 客户端，Guest 内的 Agent 以 PID 1 运行。要单步 Agent 的 RPC 实现，使用上面的独立 Agent 入口。

默认入口 [kata_vm.rs](tools/kata_vm.rs) 使用与上游 [shim-ctl](https://github.com/kata-containers/kata-containers/blob/0ae0cfe63794f8f07fe8803c32a2cc69811e42a4/src/runtime-rs/crates/shim-ctl/src/main.rs) 相同的 `RuntimeHandlerManager`。上游工具只发出 CreateContainer 且忽略错误。这里挂载容器块设备，创建并启动进程，等待退出、删除容器并关闭 VM。成功时能看到 `kata-guest-ready`、`Linux debug-sandbox`、与 Host 不同的 boot ID 和 `Kata VM shutdown complete`。Guest 标准输出和错误保存在 `$WORKDIR/guest/bundle/guest.stdout` 和 `guest.stderr`。

完成制盘后可在 macOS 运行 `python3 runtimes/kata/tests/smoke_debug.py`。该测试使用 VS Code C/C++ 扩展的 OpenDebugAD7，检查源码断点、单步、Guest 输出和正常结束。调试记录保存在忽略的 `output/` 目录。已在 Ubuntu ARM64、Guest Linux 6.1.102 和 Kata 4.4.0 上验证。

如需单独研究上游原版 `shim-ctl`，设置 `KATA_CONFIG` 指向 Kata 已安装的配置路径，并用 `dev.sh bundle` 准备 `KATA_BUNDLE`。此时 `dev.sh vm-check` 和 `dev.sh vm` 使用自定义配置。恢复默认完整流程前取消设置 `KATA_CONFIG`。VS Code 的完整 VM 入口始终使用生成的专用资产。
