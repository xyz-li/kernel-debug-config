// Exercise the same runtime manager as upstream shim-ctl, including Start and Wait.
use anyhow::{ensure, Context, Result};
use common::{
    message::Message,
    types::{ContainerConfig, ContainerProcess, ShutdownRequest, TaskRequest, TaskResponse},
};
use kata_types::mount::Mount;
use runtimes::RuntimeHandlerManager;
use std::{env, fs};
use tokio::sync::mpsc::channel;

async fn run() -> Result<()> {
    let (sender, mut events) = channel::<Message>(8);
    tokio::spawn(async move {
        while let Some(event) = events.recv().await {
            if let Some(reply) = event.resp_sender {
                let _ = reply.send(Ok(())).await;
            }
        }
    });
    let id = "kata-debug-vm";
    let manager = RuntimeHandlerManager::new(id, sender)?;
    let process = ContainerProcess::new(id, "")?;
    let bundle = fs::canonicalize(env::var("KATA_BUNDLE")?)?;
    env::set_current_dir(&bundle)?;
    let output = bundle.join("guest.stdout");
    let errors = bundle.join("guest.stderr");
    fs::File::create(&output)?;
    fs::File::create(&errors)?;
    let config = ContainerConfig {
        container_id: id.into(),
        bundle: bundle.display().to_string(),
        rootfs_mounts: vec![Mount {
            source: bundle.join("run.ext4").display().to_string(),
            fs_type: "ext4".into(),
            options: vec!["loop".into()],
            ..Default::default()
        }],
        terminal: false,
        options: None,
        stdin: None,
        stdout: Some(output.display().to_string()),
        stderr: Some(errors.display().to_string()),
    };
    // Kata puts the shim itself in the sandbox cgroup. Return to the
    // caller's leaf before teardown so the kernel allows rmdir on cgroup v2.
    let original = fs::read_to_string("/proc/self/cgroup")?;
    let result: Result<()> = async {
        let created = manager
            .handler_task_message(TaskRequest::CreateContainer(config))
            .await;
        if let Some(path) = original.trim().strip_prefix("0::/") {
            fs::write(format!("/sys/fs/cgroup/{path}/cgroup.procs"), "0")?;
        }
        created.context("create")?;
        println!("Kata Guest container created");
        manager
            .handler_task_message(TaskRequest::StartProcess(process.clone()))
            .await
            .context("start")?;
        println!("Kata Guest process started");
        let status = manager
            .handler_task_message(TaskRequest::WaitProcess(process.clone()))
            .await
            .context("wait")?;
        let stdout = fs::read_to_string(output)?;
        print!("{stdout}");
        eprint!("{}", fs::read_to_string(errors)?);
        manager
            .handler_task_message(TaskRequest::DeleteProcess(process))
            .await
            .context("delete")?;
        ensure!(
            matches!(status, TaskResponse::WaitProcess(ref s) if s.exit_code == 0),
            "guest failed {status:?}"
        );
        let host = fs::read_to_string("/proc/sys/kernel/random/boot_id")?;
        let mut lines = stdout.lines();
        ensure!(
            lines.next() == Some("kata-guest-ready"),
            "guest output missing"
        );
        ensure!(
            lines
                .next()
                .is_some_and(|s| s.starts_with("Linux debug-sandbox ")),
            "guest uname missing"
        );
        let boot = lines.next().context("guest boot ID missing")?;
        ensure!(
            boot.len() == 36 && boot != host.trim(),
            "invalid Guest boot ID"
        );
        Ok(())
    }
    .await;
    if let Err(err) = &result {
        eprintln!("{err:#}");
    }
    let shutdown = manager
        .handler_task_message(TaskRequest::ShutdownContainer(ShutdownRequest {
            container_id: id.into(),
            is_now: true,
        }))
        .await;
    result?;
    shutdown.context("shutdown")?;
    println!("Kata VM shutdown complete");
    Ok(())
}

fn main() -> Result<()> {
    let (logger, _guard) = logging::create_term_logger(slog::Level::Info);
    let _scope = slog_scope::set_global_logger(logger);
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?
        .block_on(run())
}
