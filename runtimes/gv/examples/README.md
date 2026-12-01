# 部分支持的系统调用示例

`personality_partial.c` 调用标记为 Partial Support 的 `personality(2)`：
`PER_BSD` 是 gVisor 接受的无操作 personality，`ADDR_NO_RANDOMIZE` 不受支持。
在已启动且共享本仓库目录的默认 Ubuntu Host 上，从本仓库根目录执行：

```bash
container machine run -n fc-ubuntu --root -- gcc -std=c11 -Wall -Wextra -Werror -O2 \
  -o "$(pwd)/runtimes/gv/output/personality_partial" \
  "$(pwd)/runtimes/gv/examples/personality_partial.c"
./runtimes/gv/dev.sh run --network=none do \
  "$(pwd)/runtimes/gv/output/personality_partial"
```

在本仓库的 gVisor 构建产物上，实测输出：

```text
kernel release: 4.19.0-gvisor
personality(PER_BSD [supported no-op]): success, previous=0x0
personality(query): success, previous=0x6
personality(ADDR_NO_RANDOMIZE [unsupported]): -1, errno=22 (Invalid argument)
personality(query after rejected call): success, previous=0x6
```

读回的 `0x6` 证明受支持的参数被记录；失败后仍为 `0x6`，证明不支持的参数没有改变状态。这里的“不支持”是 gVisor 的实现限制，不是缺少宿主机权限。

## 在 Sentry 中调试系统调用

程序默认运行一次就退出；附加调试器时传入 `--loop`，每两秒重复调用。先按上面的命令编译，再从本仓库根目录操作：

1. 用 VSCode 打开 `runtimes/gv/output/debug.local.code-workspace`，在 `gvisor-source/pkg/sentry/syscalls/linux/sys_personality.go` 的 `Personality` 函数中设置断点。建议在读取 `personality := args[0].Uint()`、检查 `allowedPersonalityBits`、返回 `EINVAL` 和调用 `t.SetPersonality` 的位置设断点。
2. 在终端 1 启动持续运行的沙箱：

   ```bash
   ./runtimes/gv/dev.sh run --network=none do \
     "$(pwd)/runtimes/gv/output/personality_partial" --loop
   ```

3. 在终端 2 执行 `./runtimes/gv/dev.sh ps`，找到命令以 `runsc-sandbox ... boot` 开始的 **Sentry 的 Linux PID**。若同时运行多个沙箱，可用 `container machine run -n fc-ubuntu --root -- ps -eo pid,ppid,args` 找到带 `personality_partial --loop` 的 `runsc` 控制进程，再根据它的 PID 匹配 Sentry 行的 PPID。
4. 选择 VSCode 配置 **gVisor: Attach Sentry or Gofer (Linux PID)**，按 F5，选择 `local` 并输入该 PID。继续运行后，下一轮 `personality` 调用会命中断点。

在断点处查看 `args[0].Uint()`：`PER_BSD` 是 `0x6`，查询值是 `0xffffffff`，`ADDR_NO_RANDOMIZE` 是 `0x40000`。对最后一种参数，单步可看到它不在 `allowedPersonalityBits` 中，因此返回 `EINVAL`；查询调用则返回当前的 `t.Personality()`。完成后先在调试器中 **Disconnect**，再到终端 1 按 Ctrl+C 结束沙箱。

这里要附加到 **Sentry**，而不是启动 `runsc` 控制进程的调试配置；系统调用的实现运行在 Sentry 中。
如果前置任务终端已显示 `DAP server listening at: 127.0.0.1:38697`，但 VSCode 仍提示“运行 preLaunchTask 后存在错误”，检查“问题”面板。后台任务就绪时，VSCode 可能把工作区中与该任务无关的诊断也计入错误；此时点 **仍要调试** 即可继续附加。若终端没有显示监听地址，先查看任务终端中的实际报错。
一次只能有一个 gVisor Attach/Launch 调试会话使用端口 `38697`。若前置任务提示端口被占用，先在 VSCode 执行 **Tasks: Terminate Task** 结束旧的 `gVisor: Start Delve DAP` 任务，再重试 F5；这会让 Delve 从旧进程 detach。
