# runc 源码调试

调试 [`opencontainers/runc`](https://github.com/opencontainers/runc) 的 Go CLI 和 `libcontainer` 容器启动流程。macOS 复用公共 Ubuntu Host（默认 `fc-ubuntu`），Linux 主机直接以 root 运行；runc 本身不需要 KVM。VSCode 使用 **Go** 扩展和 Linux Delve DAP。

## 快速开始

在本配置仓库根目录执行，源码目录可自行选择：

```bash
git clone https://github.com/opencontainers/runc.git /path/to/runc
./runtimes/runc/dev.sh bind /path/to/runc
./runtimes/runc/dev.sh setup
./runtimes/runc/dev.sh doctor
```

已有 Ubuntu Host 可直接复用；首次创建见 [公共 Host 指南](../common/host/README.md)。Linux 需要允许 ptrace、创建 namespace、挂载文件系统，并提供可写 cgroup 层级；普通受限容器通常无法运行完整示例。

在 VSCode 选择 **文件 → 从文件打开工作区**，打开 `runtimes/runc/output/debug.local.code-workspace`。工作区包含 `runc-debug` 和 `runc-source`，断点设在后者。在 `runc-debug` 上右键选择 **在集成终端中打开** 后，以下命令均使用 `./dev.sh`。

| VSCode 配置 | F5 执行过程 | 用途 |
| --- | --- | --- |
| `runc: Launch CLI (remote Delve)` | 构建 → 启动 Delve → `runc --version` | CLI 入口、源码映射和单步 |
| `runc: Run OCI container (remote Delve)` | 构建 → 准备 bundle → 启动 Delve → `runc run` | Go 容器启动、父进程与 init 子进程通信 |
| `runc: Create OCI container (remote Delve)` | 构建 → 准备 bundle → 启动 Delve → `runc create` | 分开观察 create / start 生命周期 |
| `runc: Attach Go process (Linux PID)` | 启动 Delve → 附加指定进程 | 已运行的 runc Go 进程；不会重新构建 |

Launch 配置使用 `stopOnEntry`。先在 `main.go` 的 `main` 或下表中的函数设置断点，再按 F5 继续；F10 单步跳过，F11 单步进入。修改源码后，停止会话并重新按 F5，会增量构建。

## 调试真实 OCI 容器

`bundle` 调用本次构建的 `runc spec`，保留上游的 mount、namespace 和 capability 默认配置，加入 Ubuntu `busybox-static` 作为 rootfs，并关闭交互终端。默认进程输出 `runc-ready` 后执行 `sleep 300`；网络处于独立 namespace，不配置外网。

选择 **Run OCI container**，在源码中设置断点：

| 源码 | 断点建议 | 观察内容 |
| --- | --- | --- |
| `run.go` | `runCommand` 的 `Action` | CLI 参数与 OCI spec 加载 |
| `utils_linux.go` | `startContainer`、`runner.run` | 容器配置、启动动作和进程对象 |
| `libcontainer/container_linux.go` | `(*Container).start` | 容器 ID、init 进程创建与启动准备 |
| `libcontainer/process_linux.go` | `(*initProcess).start` | bootstrap 数据、同步协议、cgroup |

示例默认使用 `--root=/var/tmp/runc-debug/state`、bundle `/var/tmp/runc-debug/bundle` 和容器 ID `runc-debug`。暂停期间可查看 `c.id`、`process` 等变量；继续后容器会运行约 300 秒。在另一个 `runc-debug` 终端执行：

```bash
./dev.sh run state runc-debug
./dev.sh run exec runc-debug /bin/echo exec-ready
./dev.sh ps
```

选择 **Create OCI container** 时，继续至 runc 退出后容器保持 `created` 状态，再执行：

```bash
./dev.sh run state runc-debug
./dev.sh run start runc-debug
./dev.sh run exec runc-debug /bin/uname -a
./dev.sh stop
```

结束调试后执行 `./dev.sh stop` 清理示例容器；它只在本环境的 state root 中删除 `RUNC_ID`，不会清理其他运行时。异常终止调试器可能留下容器，出现 ID 已存在时也先执行这个命令。容器已退出并自动删除时，`stop` 报不存在是正常的。

手工构建和启动也可执行：

```bash
./dev.sh build
./dev.sh bundle
./dev.sh run run --bundle=/var/tmp/runc-debug/bundle runc-debug
```

首次创建 bundle 时可指定进程，如 `./dev.sh bundle /bin/echo hello`。已有 `config.json` 会完整保留，再次 F5 不会重置手工修改；想换进程可编辑 Linux 中的该文件，或在 `.env` 指定新的 `RUNC_BUNDLE`。非空但缺少配置的目录会报错，不会被覆盖。

## Attach 和子进程边界

用 `./dev.sh ps` 查看 **Host runc processes**，选择仍在运行的 runc Go 进程 PID。Attach 第一个提示选 `local`，第二个提示填写 Linux PID；`local` 指 Delve 所在的 Ubuntu。`runc list` / `state` 中的 PID 通常是容器负载（例如 BusyBox），不能据此附加 Go 调试器。短命的 `create` / `start` 命令优先用 Launch，并按需要修改 `args`。

Launch 跟踪 runc 父进程。`libcontainer` 的 init 重执行属于另一个进程，Delve 不会由此自动命中其 Go 初始化代码。`libcontainer/nsenter/nsexec.c` 还在 Go runtime 启动前由 [CGo constructor](https://github.com/opencontainers/runc/blob/main/libcontainer/nsenter/nsenter.go) 执行，应使用 Linux GDB 调试对应 C 进程；上述父进程 Go 断点不能覆盖它。容器中的应用程序也需要自己的调试器。

## 构建与调试通道

`build` 在 Linux 执行 `CGO_ENABLED=1 go build -mod=vendor -gcflags='all=-N -l'`，保留 DWARF 和源码绝对路径，输出 `bin/runc` 与 `bin/source.commit`。不会执行 `make install` 或替换系统 runc；构建缓存使用公共 Linux 工具目录。源码需对 Host 可见，macOS 默认依靠 home-mount 保持两端路径一致。

构建标签默认是 `seccomp urfave_cli_no_template godbus_no_tcp`，因此需要 `libseccomp-dev`。当前上游 Makefile 还默认启用可选 `libpathrs`；本调试配置显式选择上述标签，使用 Go 路径处理实现。需要调试 libpathrs 分支时，按 [上游构建说明](https://github.com/opencontainers/runc/blob/main/README.md#libpathrs) 安装依赖，再在 `.env` 的 `RUNC_BUILD_TAGS` 增加 `libpathrs`。Go 最低版本以绑定源码的 `go.mod` 为准，可通过 `GO_VERSION` 调整。

F5 复用 [公共 DAP bridge 与会话清理](../common/README.md)。Linux 与 macOS 均只监听 `127.0.0.1:38698`，与 gVisor 默认端口分开；Go 扩展经 Apple Container / socat 连接 Linux `dlv dap`。前置任务等待 `DAP server listening at:` 后才启动调试，正常断开会释放调试器和锁。首次 `setup` 安装依赖及校验 SHA256 的官方 Go，日常 F5 不再运行它。

个人配置见 [`.env.example`](.env.example)。更改 `DEBUG_PORT` 时同步修改 `.vscode/launch.json`；更改 `WORKDIR`、`RUNC_BUNDLE` 或 `RUNC_ID` 时，同步修改 Run / Create 配置的 `args`。源码目录改变后重新 `bind`。

## 验证

```bash
python3 -m unittest discover -s runtimes/runc/tests -v
python3 -m unittest discover -s runtimes/common/tests -v
python3 -m unittest discover -s tests -v
```

bundle 测试覆盖参数原样传递、保留上游配置、已有数据保护和生成失败清理；公共测试检查绑定路径、F5 构建顺序、DAP 就绪标记与 Attach 不重编译。

已在公共 Ubuntu ARM64 Host 上用 upstream `7403426c0f95`（`1.6.0+dev`）、Go `1.26.2` 验证：源码构建、真实 OCI `run/create/start/exec` 与删除；经 macOS → Apple Container → Linux Delve DAP 命中 `main.main` 和 `libcontainer.(*Container).start` 源码断点，读取 `c.id` / `process` 并单步，继续后容器正常运行。Attach / Disconnect 保留目标进程和容器，测试结束后示例容器已清理。上述三个测试套件共 31 项通过；尚未验证 init 子进程或 C nsexec 的源码调试。
