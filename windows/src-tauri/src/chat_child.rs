//! Windows helper for Codex stdio. This process owns no console or PTY.
//! Wait on the same startup event as the terminal launcher, then let Codex
//! inherit the original handles, including for the npm .cmd shim.
use std::{
    env,
    os::windows::{
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
        process::CommandExt,
    },
    path::PathBuf,
    process::{Command, Stdio},
};
use windows_sys::Win32::{
    Foundation::WAIT_OBJECT_0,
    System::Threading::{
        CREATE_NO_WINDOW, OpenEventW, SYNCHRONIZATION_SYNCHRONIZE, WaitForSingleObject,
    },
};

pub fn run() -> Option<i32> {
    let gate = env::var("WORKBENCH_CHAT_GATE").ok()?;
    let guid = gate.strip_prefix("Local\\AgentWorkbench-")?;
    uuid::Uuid::parse_str(guid).ok()?;
    let wide: Vec<u16> = gate.encode_utf16().chain([0]).collect();
    // SAFETY: the name is NUL terminated and the returned handle is owned here.
    let handle = unsafe { OpenEventW(SYNCHRONIZATION_SYNCHRONIZE, 0, wide.as_ptr()) };
    if handle.is_null() {
        return None;
    }
    let event = unsafe { OwnedHandle::from_raw_handle(handle) };
    if unsafe { WaitForSingleObject(event.as_raw_handle(), 10000) } != WAIT_OBJECT_0 {
        return None;
    }
    let cli = PathBuf::from(env::var_os("WORKBENCH_CHAT_CLI")?);
    let args: Vec<String> = serde_json::from_str(&env::var("WORKBENCH_CHAT_ARGS").ok()?).ok()?;
    if !cli.is_absolute()
        || !cli.is_file()
        || args.get(0..3)? != ["app-server", "--listen", "stdio://"]
        || args[3..]
            .chunks(2)
            .any(|pair| pair.len() != 2 || pair[0] != "-c")
    {
        return None;
    }
    let mut child = match cli.file_name()?.to_str()?.to_ascii_lowercase().as_str() {
        "codex.exe" | "codex.cmd" => Command::new(&cli),
        "codex.ps1" => {
            let mut shell = Command::new("powershell.exe");
            shell
                .args(["-NoLogo", "-NoProfile", "-NonInteractive", "-File"])
                .arg(&cli);
            shell
        }
        _ => return None,
    };
    child
        .args(args)
        .env_remove("WORKBENCH_CHAT_GATE")
        .env_remove("WORKBENCH_CHAT_CLI")
        .env_remove("WORKBENCH_CHAT_ARGS")
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::null())
        .status()
        .ok()?
        .code()
}
