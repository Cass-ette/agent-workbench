// Prevents additional console window on Windows in release, DO NOT REMOVE!!
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

#[cfg(windows)]
mod chat_child;

fn main() {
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
