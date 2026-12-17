# containerd 源码调试

调试 [`containerd/containerd`](https://github.com/containerd/containerd) 的 daemon、`ctr` 和 `containerd-shim-runc-v2`。macOS 复用公共 Ubuntu Host（默认 `fc-ubuntu`），Linux 直接以 root 运行；使用 VSCode **Go** 扩展和 Linux Delve DAP。

## 快速开始

在本配置仓库根目录执行，源码目录可自行选择：

```bash
git clone https://github.com/containerd/containerd.git /path/to/containerd
./runtimes/containerd/dev.sh bind /path/to/containerd
./runtimes/containerd/dev.sh setup
./runtimes/containerd/dev.sh doctor
```

已有 Ubuntu Host 可直接复用；首次创建见 [公共 Host 指南](../common/host/README.md)。Linux 需要允许 ptrace、创建 namespace、挂载文件系统，并提供可写 cgroup 层级；containerd 的 runc 示例不需要 KVM。

在 VSCode 选择 **文件 → 从文件打开工作区**，打开 `runtimes/containerd/output/debug.local.code-workspace`。工作区包含 `containerd-debug` 和 `containerd-source`，断点设在后者。在 `containerd-debug` 上右键选择 **在集成终端中打开** 后，以下命令使用 `./dev.sh`。

| VSCode 配置 | F5 执行过程 | 用途 |
| --- | --- | --- |
| `containerd: Launch daemon (remote Delve)` | 构建 → 准备独立配置/rootfs → 启动 Delve → daemon | 启动、插件初始化、gRPC 服务与任务管理 |
| `containerd: Launch ctr CLI (remote Delve)` | 构建 → 启动 Delve → `ctr --version` | CLI 入口；可修改 args 调试其他命令 |
| `containerd: Attach daemon or shim (Linux PID)` | 启动 Delve → 附加指定 Linux PID | 已运行的 daemon 或 shim；不重新构建 |

Launch 使用 `stopOnEntry`。先在源码设置断点，再按 F5 继续；F10 单步跳过，F11 单步进入。修改源码后停止会话并重新 F5，会增量构建。首次需先完成 `setup`，构建失败时先修复错误。

## daemon 和真实容器

选择 **Launch daemon**，继续至日志显示 `containerd successfully booted`。在另一个 `containerd-debug` 终端执行：

```bash
./dev.sh ctr version
./dev.sh ctr plugins list
./dev.sh example
```

`example` 使用 `ctr run --rm --rootfs`、本次构建的 runc-v2 shim 和静态 BusyBox rootfs，默认输出 `containerd-ready` 后执行 `sleep 300`。它不需要拉取镜像或配置 CNI；运行期间可在另一个终端执行：

```bash
./dev.sh ps
./dev.sh ctr tasks exec --exec-id probe debug-sandbox /bin/echo exec-ready
./dev.sh cleanup
```

`cleanup` 强制删除本环境 namespace 中名为 `CONTAINERD_ID` 的示例任务和容器；负载因强制清理以 137 退出是正常的。也可运行短命令：`./dev.sh example /bin/echo hello`。结束调试前先清理示例，再在 VSCode 停止调试。

建议断点：

| 源码 | 函数或位置 | 触发方式 |
| --- | --- | --- |
| `cmd/containerd/main.go` | `main` | Launch daemon |
| `cmd/containerd/command/main.go` | `App` 的 Action | daemon 配置、启动与信号处理 |
| `plugins/services/containers/local.go` | `(*local).Create` | `./dev.sh example`，查看 `req.Container.ID` |
| `plugins/services/tasks/local.go` | `(*local).Create` / `Exec` | 创建任务或 `ctr tasks exec` |
| `core/runtime/v2/` | task / shim 管理方法 | 容器启动与 shim 连接 |
| `cmd/ctr/main.go`、`cmd/ctr/commands/` | CLI main / Action | Launch ctr，按需修改 args |

源码版本之间函数名可能变化，以绑定 checkout 为准。daemon 暂停时，`ctr` 请求会等待；继续执行并完成 RPC 后，终端命令才返回。

## ctr 查询和创建命令的 daemon 断点入口

先使用 **Launch daemon**，或 Attach 到 `./dev.sh ps` 输出的 **daemon PID**。在 `containerd-source` 中找到下表的方法，在函数体第一条可执行语句上按 F9，再继续运行。`cmd/ctr/` 中的断点属于客户端；下表的 `plugins/services/` 代码均运行在 daemon 中。

当前 checkout 的命令是 `ctr tasks ps <容器 ID>`。列出所有任务使用 `ctr tasks list`，列出容器元数据使用 `ctr containers list`；本仓库的 `./dev.sh ps` 还会显示 daemon/shim PID，随后调用 `ctr tasks list`。

以下路径相对 containerd 源码根目录；行号是 `9f3f084b43b2` 中实测可停靠的函数体语句，更新源码后以函数名为准。移动或重新绑定源码后重新 `build`，让二进制的 DWARF 路径与当前工作区一致。

| 触发命令（在 `containerd-debug` 终端执行） | daemon 的 gRPC 入口断点 | 下一层业务实现断点 |
| --- | --- | --- |
| `./dev.sh ctr tasks list` 或 `./dev.sh ps` | `plugins/services/tasks/service.go:83`，`(*service).List` | `plugins/services/tasks/local.go:427`，`(*local).List` |
| `./dev.sh ctr tasks ps debug-sandbox` | `plugins/services/tasks/service.go:99`，`(*service).ListPids` | `plugins/services/tasks/local.go:491`，`(*local).ListPids`；查看 `r.ContainerID` |
| `./dev.sh ctr containers list` | `plugins/services/containers/service.go:70`，`(*service).ListStream` | `plugins/services/containers/local.go:109`，`(*local).ListStream` |
| `./dev.sh create`（封装 `ctr containers create --rootfs`） | `plugins/services/containers/service.go:94`，`(*service).Create` | `plugins/services/containers/local.go:123`，`(*local).Create`；查看 `req.Container.ID`、`req.Container.Spec` |
| `./dev.sh ctr tasks start --detach debug-sandbox`：创建进程阶段 | `plugins/services/tasks/service.go:63`，`(*service).Create` | `plugins/services/tasks/local.go:172`，`(*local).Create`；查看 `r.ContainerID` |
| 同一条 `tasks start`：启动进程阶段 | `plugins/services/tasks/service.go:67`，`(*service).Start` | `plugins/services/tasks/local.go:296`，`(*local).Start` |

gRPC 层将请求转交 `s.local`，从入口 F11 可进入对应业务实现。当前 `containers list` 客户端优先使用流式 `ListStream`；只有该 RPC 未实现时才回退到 `List`，所以仅在 `containers/local.go` 的 `List` 中打断点可能不会命中。`tasks ps` 在 `ListPids` 前还会查询 container/task 信息，若同时设置 `Get` 断点，会先停在那些请求上。

### 分步观察创建、启动和 ps

先准备 rootfs 并启动调试中的 daemon。在终端依次执行下面的命令；每次命中断点后，先在 VSCode 按 F5 继续，让终端命令完成，再执行下一步。示例使用默认容器 ID `debug-sandbox`，请先确认该 ID 未被占用。

```bash
# 1. 只创建元数据：命中 containers.service.Create → containers.local.Create。
#    默认负载为 /bin/sleep 300，也可使用 ./dev.sh create /bin/echo hello。
./dev.sh create
./dev.sh ctr containers list

# 2. 创建并启动 task：依次命中 tasks.Create → tasks.Start。
./dev.sh ctr tasks start --detach debug-sandbox

# 3. 比较任务列表和容器内进程查询。
./dev.sh ctr tasks list
./dev.sh ctr tasks ps debug-sandbox

# 4. 继续至查询命令返回后清理示例。
./dev.sh cleanup
```

`containers create` 本身不会启动 shim/runc，也不会命中 `tasks.Create`；它创建的是容器元数据和 OCI spec。`tasks start` 才会创建任务，经 daemon 的 `core/runtime/v2/task_manager.go` 的 `(*TaskManager).Create` 启动 shim，再发送 task Create/Start 请求。`./dev.sh example` 封装的 `ctr run` 会连着执行这几个阶段，也可用同一组断点观察完整流程。

在 VSCode **终端 → 运行任务** 中也可直接选择 `containerd: List container metadata`、`List tasks`、`List processes in container`、`Create example metadata` 和 `Start existing container task`。查询进程和启动任务会提示输入容器 ID；`create` 与 `cleanup` 使用 `.env` 中的 `CONTAINERD_ID`，默认 `debug-sandbox`。这些任务通过独立 daemon 的 socket 和 namespace 发送请求，不会切换调试对象到 ctr。

## Attach daemon / shim

需要在不同进程之间切换调试时，先用终端启动 daemon：

```bash
./dev.sh build
./dev.sh prepare
./dev.sh run
```

保持该终端运行；另开终端执行 `./dev.sh example`，再用 `./dev.sh ps` 查询 PID。输出明确区分 `daemon PID`、`shim PID`；tasks 表中的 PID 是容器负载，不能用作 Go Attach 的 PID。

选择 **Attach daemon or shim**，第一个提示选 `local`，第二个提示填写 Linux daemon 或 shim PID；`local` 指 Delve 所在的 Ubuntu Host。结束 Attach 使用 Disconnect，目标进程继续运行。所有配置共用本环境的一个 DAP 端口，切换前先断开当前调试会话。

调试 shim 时，在 `cmd/containerd-shim-runc-v2/task/service.go` 的 `(*service).Exec` 设置断点，附加 `shim PID`，继续后从另一个终端发送：

```bash
./dev.sh ctr tasks exec --exec-id shim-probe debug-sandbox /bin/echo shim-ready
```

命中后可查看 `r.ID`、`r.ExecID` 等请求参数。daemon Launch 不会自动跟踪 shim；shim 再启动的 runc 和容器负载也属于独立进程。runc Go 调试可参考 [runc 环境](../runc/README.md)。

结束时先 Disconnect，执行 `./dev.sh cleanup`，再在 daemon 终端按 Ctrl+C，或执行 `./dev.sh stop`。`stop` 通过精确的二进制和配置路径识别本环境 daemon，再发送 SIGTERM；它不删除容器、不强杀 shim，也不操作系统 containerd。daemon 被调试器暂停时，需先继续或从调试器结束会话。

## 独立配置与构建

默认路径和设置：

| 项目 | 默认值 |
| --- | --- |
| Linux 工作目录 | `/var/tmp/containerd-debug` |
| daemon 配置 | `$WORKDIR/config.toml` |
| 数据、运行状态、opt | `$WORKDIR/root`、`$WORKDIR/state`、`$WORKDIR/opt` |
| gRPC / ttrpc / debug | `$WORKDIR/containerd.sock`、`containerd.sock.ttrpc`、`debug.sock` |
| namespace / 示例容器 ID | `containerd-debug` / `debug-sandbox` |
| Delve DAP | macOS / Linux 均只监听 `127.0.0.1:38699` |
| runc | Host `PATH` 中的 `runc`；可设置 `CONTAINERD_RUNC_BINARY` |

`prepare` 根据本次二进制 `containerd config default` 的配置版本生成文件，支持 version 2/3/4 的配置结构；version 4 还将 shim socket 放在 `$WORKDIR/shim-sockets`。该目录受 Linux Unix socket 长度限制，含目录名最长 42 字节，修改 `WORKDIR` 时使用短路径。已有配置和 rootfs 完整保留；启动第二个同配置 daemon 会提前报错。

默认关闭 CRI、podsandbox、NRI 和 gRPC TCP 插件，专注 `ctr` / runc 的调试流程。要调试 CRI 或 Kubernetes 接入，在 Linux 中编辑独立的 `config.toml` 并准备对应 CNI / CRI 配置；本示例未覆盖该流程。普通 `ctr images pull/run` 也可手工使用，但需要可用镜像仓库和 snapshotter。

`build` 在 Linux 构建 `containerd`、`ctr`、`containerd-shim-runc-v2`，使用 `CGO_ENABLED=0`、vendor 依赖、`-gcflags='all=-N -l'`，保留 DWARF 和源码绝对路径。三个二进制均写入本目录 `bin/`，不会执行 `make install` 或替换系统 containerd。显式 Go 构建也保证 shim 应用相同的调试参数；默认标签见 [`.env.example`](.env.example)。该构建关闭可选 Btrfs/CGo 支持，和上游完整发行构建的功能范围不同。上游构建入口见 [BUILDING.md](https://github.com/containerd/containerd/blob/main/BUILDING.md) 和 [Makefile](https://github.com/containerd/containerd/blob/main/Makefile)。

`GO_VERSION` 默认为 `latest`，运行 `setup` 时选择 Go 官方最新稳定版；共享或本地 `.env` 中的显式配置优先。`setup` 下载官方 Go 并核对 SHA256，通过 Go module 安装 Delve。需要让 Delve 支持当前 Go 版本；若共用的旧 Delve 不兼容，按对应版本重新安装。runc 版本要求以源码 [docs/RUNC.md](https://github.com/containerd/containerd/blob/main/docs/RUNC.md) 为准，可将 `CONTAINERD_RUNC_BINARY` 指向自行构建的兼容二进制。

F5 使用 [公共 DAP 通道](../common/README.md)，等待 Linux Delve 输出就绪后才连接；正常断开会释放调试器和锁。macOS 与 Linux 依靠 home-mount 看到相同绝对源码路径，Go 的构建缓存保存在 Linux 工具目录。

更改 `DEBUG_PORT` 时同步修改 `.vscode/launch.json`；更改 `WORKDIR` 时同步修改 daemon Launch 的 `--config`。修改 namespace / ID 后，手工 ctr 示例命令也使用新值。源码路径改变后重新 `bind`。

## 验证

```bash
python3 -m unittest discover -s runtimes/containerd/tests -v
python3 -m unittest discover -s runtimes/common/tests -v
python3 -m unittest discover -s tests -v
```

单元测试覆盖配置版本与路径隔离、已有配置/rootfs 保护、重复 daemon 检查、进程识别、源码绑定和 F5 任务顺序。

2026-12-01 已在公共 Ubuntu ARM64 Host 上用 upstream `9f3f084b43b2`、Go `1.27.0`、Delve `1.27.2` 验证三个二进制构建和 version 4 独立配置。实测覆盖 daemon / ctr Launch、BusyBox 容器运行与清理、daemon `containers.(*local).Create` 和 shim `task.(*service).Exec` 源码断点、请求变量读取和单步；Attach 断开后 daemon 和容器继续运行，测试结束后相关进程已清理。containerd、公共工具、布局和 runc 四个回归套件共 37 项通过。version 2/3 配置结构仅做单元验证，未实测旧版 daemon；CRI/Kubernetes 接入未验证。

2026-12-02 在同一源码版本的独立测试 daemon/namespace 中，验证 `containers list`、`tasks list`、`create`、`tasks start --detach` 和 `tasks ps`：上表 gRPC 入口及 local 业务实现共 12 处源码断点全部命中，读取 `req.Container.ID` / `r.ContainerID` 与测试容器一致。测试容器、shim 和 daemon 已清理；公共接线测试 8 项通过。
