// Prevents additional console window on Windows in release, DO NOT REMOVE!!
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

#[cfg(windows)]
mod chat_child;

fn main() {
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--resume-codex")) {
        #[cfg(windows)]
        unsafe {
            use windows_sys::Win32::System::Console::{ATTACH_PARENT_PROCESS, AttachConsole};
            // Packaged builds use the GUI subsystem. Attach to the PowerShell
            // console that is waiting on this invocation before starting Codex.
            AttachConsole(ATTACH_PARENT_PROCESS);
        }
        match windows_lib::external_resume::run() {
            Ok(code) => std::process::exit(code),
            Err(message) => { eprintln!("{message}"); std::process::exit(1); }
        }
    }

    #[cfg(windows)]
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--chat-child")) {
        std::process::exit(chat_child::run().unwrap_or(1));
    }

    if std::env::args().nth(1).as_deref() == Some("--screen-mcp") {
        windows_lib::tools::screen_mcp();
        return;
    }
    windows_lib::run()
}
