#![cfg(windows)]

#[allow(dead_code)]
#[path = "../src/terminal_job.rs"]
mod terminal_job;

use std::{
    io::{BufRead, BufReader, Write},
    os::windows::process::CommandExt,
    process::{Command, Stdio},
    sync::mpsc,
    time::Duration,
};

#[test]
fn bundled_chat_helper_waits_for_job_and_keeps_npm_stdio_bidirectional() {
    let dir = std::env::temp_dir().join(format!("wb chat {}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let cli = dir.join("codex.cmd");
    // Use Node to read lines instead of cmd's SET /P, which is console oriented.
    // GitHub Actions installs Node before the Windows test suite.
    std::fs::write(&cli, "@echo off\r\nnode \"%~dp0echo.cjs\" %*\r\n").unwrap();
    std::fs::write(
        dir.join("echo.cjs"),
        r#"
        const argv = process.argv.slice(2);
        if (argv.slice(0,3).join(' ') !== 'app-server --listen stdio://') process.exit(10);
        const input = require('readline').createInterface({input: process.stdin});
        input.on('line', line => console.log(line));
    "#,
    )
    .unwrap();
    let job = terminal_job::TerminalJob::new().unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_windows"))
        .arg("--chat-child")
        .env("WORKBENCH_CHAT_CLI", &cli)
        .env("WORKBENCH_CHAT_GATE", job.gate_name())
        .env(
            "WORKBENCH_CHAT_ARGS",
            r#"["app-server","--listen","stdio://","-c","model_provider=openai"]"#,
        )
        .creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    job.attach(&child).unwrap();
    let mut input = child.stdin.take().unwrap();
    let reader = BufReader::new(child.stdout.take().unwrap());
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        for line in reader.lines() {
            if tx.send(line.unwrap()).is_err() {
                break;
            }
        }
    });
    for packet in [r#"{"action":"你好"}"#, r#"{"action":"second"}"#] {
        writeln!(input, "{packet}").unwrap();
        assert_eq!(rx.recv_timeout(Duration::from_secs(15)).unwrap(), packet);
    }
    drop(input);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while child.try_wait().unwrap().is_none() {
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(25));
    }
    assert!(child.wait().unwrap().success());
    std::fs::remove_dir_all(dir).unwrap();
}
