//! Workspace links are resolved only after a user action. The phone operation
//! returns plain text only. Revealing a file in Explorer is desktop-only.
use crate::AppState;
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    io::Read,
    path::{Component, Path, PathBuf},
};

const UNAVAILABLE: &str = "无法确认当前会话的项目目录。";
const DENIED: &str = "只能查看当前项目中可访问的普通文件。";
const UNSUPPORTED: &str = "仅支持预览不超过 256 KiB 的 UTF-8 文本文档。";
const LIMIT: u64 = 256 * 1024;

fn workspace(state: &AppState, id: &str) -> Result<PathBuf, String> {
    let chat = state
        .chats
        .lock()
        .map_err(|_| UNAVAILABLE)?
        .get(id)
        .cloned();
    if let Some(chat) = chat {
        return chat
            .external_target()
            .map(|(_, _, dir)| dir)
            .map_err(|_| UNAVAILABLE.into());
    }
    let handle = state
        .terminals
        .lock()
        .map_err(|_| UNAVAILABLE)?
        .get(id)
        .cloned()
        .ok_or(UNAVAILABLE)?;
    let watch = handle.conversation.watch.get().ok_or(UNAVAILABLE)?;
    watch.current_id(&handle).ok_or(UNAVAILABLE)?;
    Ok(watch.workspace.clone())
}

fn permitted(name: &str) -> bool {
    if name.starts_with('.')
        || name.ends_with([' ', '.'])
        || name.contains([':', '\\', '*', '?', '<', '>', '|', '"'])
    {
        return false;
    }
    let lower = name.to_lowercase();
    let stem = lower.split('.').next().unwrap_or("").trim_end();
    if matches!(stem, "con" | "prn" | "aux" | "nul" | "conin$" | "conout$")
        || (stem.starts_with("com") || stem.starts_with("lpt"))
            && stem.len() == 4
            && stem.as_bytes()[3].is_ascii_digit()
    {
        return false;
    }
    ![
        "secret",
        "credential",
        "password",
        "passwd",
        "auth.",
        "token",
        "api_key",
        "api-key",
        "apikey",
        "private_key",
        "private-key",
        "id_ed25519",
        "id_rsa",
        "access_key",
        "access-key",
        "密钥",
        "密码",
        "令牌",
        "凭据",
    ]
    .iter()
    .any(|s| lower.contains(s))
        && !matches!(
            stem,
            "key" | "keys" | "auth" | "login" | "cookies" | "cookie" | "env" | "private"
        )
}

fn regular(meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_REPARSE_POINT, FILE_ATTRIBUTE_SYSTEM,
        };
        if meta.file_attributes()
            & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_SYSTEM)
            != 0
        {
            return false;
        }
    }
    !meta.is_symlink() && (meta.is_dir() || meta.is_file())
}

fn resolve(root: &Path, raw: &str) -> Result<PathBuf, String> {
    if raw.is_empty()
        || raw.len() > 4096
        || raw.chars().any(char::is_control)
        || raw.replace('\\', "/").starts_with("//")
        || !root.is_absolute()
        || !regular(&fs::symlink_metadata(root).map_err(|_| DENIED)?)
    {
        return Err(DENIED.into());
    }
    // file-style Markdown destinations on Windows may include a leading slash before a drive.
    let raw = match raw.as_bytes() {
        [b'/', drive, b':', b'/' | b'\\', ..] if drive.is_ascii_alphabetic() => &raw[1..],
        _ => raw,
    };
    let path = Path::new(raw);
    let relative = if path.is_absolute() {
        path.strip_prefix(root).map_err(|_| DENIED)?
    } else {
        path
    };
    let mut current = root.to_path_buf();
    for component in relative.components() {
        match component {
            Component::CurDir => continue,
            Component::Normal(name) if permitted(name.to_str().ok_or(DENIED)?) => {
                current.push(name)
            }
            _ => return Err(DENIED.into()),
        }
        if !regular(&fs::symlink_metadata(&current).map_err(|_| DENIED)?) {
            return Err(DENIED.into());
        }
    }
    let base = fs::canonicalize(root).map_err(|_| DENIED)?;
    let result = fs::canonicalize(&current).map_err(|_| DENIED)?;
    if result == base
        || !result.starts_with(&base)
        || !result.is_file()
        || !result
            .strip_prefix(&base)
            .map_err(|_| DENIED)?
            .components()
            .all(|c| c.as_os_str().to_str().is_some_and(permitted))
    {
        return Err(DENIED.into());
    }
    Ok(result)
}

#[cfg(windows)]
fn verify_handle(file: &File, path: &Path) -> Result<(), String> {
    use std::{
        ffi::OsString,
        os::windows::{ffi::OsStringExt, io::AsRawHandle},
    };
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, GetFileInformationByHandle, GetFinalPathNameByHandleW,
    };
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    let mut data = vec![0u16; 32768];
    // Check the open handle before reading, in case a parent was replaced.
    let size = unsafe {
        if GetFileInformationByHandle(file.as_raw_handle(), &mut info) == 0
            || info.nNumberOfLinks != 1
        {
            return Err(DENIED.into());
        }
        GetFinalPathNameByHandleW(
            file.as_raw_handle(),
            data.as_mut_ptr(),
            data.len() as u32,
            0,
        )
    } as usize;
    if size == 0 || size >= data.len() || PathBuf::from(OsString::from_wide(&data[..size])) != path
    {
        return Err(DENIED.into());
    }
    Ok(())
}
#[cfg(not(windows))]
fn verify_handle(file: &File, path: &Path) -> Result<(), String> {
    use std::os::unix::fs::MetadataExt;
    let meta = file.metadata().map_err(|_| DENIED)?;
    let target = fs::symlink_metadata(path).map_err(|_| DENIED)?;
    if meta.nlink() != 1 || meta.dev() != target.dev() || meta.ino() != target.ino() {
        return Err(DENIED.into());
    }
    Ok(())
}

fn read_document(path: &Path) -> Result<Value, String> {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if !matches!(
        ext.as_str(),
        "md" | "mdx" | "markdown" | "txt" | "rst" | "csv"
    ) {
        return Err(UNSUPPORTED.into());
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let file = options.open(path).map_err(|_| DENIED)?;
    let meta = file.metadata().map_err(|_| DENIED)?;
    if !meta.is_file() || !regular(&meta) || meta.len() > LIMIT {
        return Err(UNSUPPORTED.into());
    }
    verify_handle(&file, path)?;
    let mut text = String::new();
    file.take(LIMIT + 1)
        .read_to_string(&mut text)
        .map_err(|_| UNSUPPORTED)?;
    if text.len() as u64 > LIMIT
        || text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\r' | '\n' | '\t'))
    {
        return Err(UNSUPPORTED.into());
    }
    let name = path.file_name().and_then(|s| s.to_str()).ok_or(DENIED)?;
    Ok(json!({"name":name,"text":text}))
}

pub(super) fn preview(state: &AppState, session_id: &str, path: &str) -> Result<Value, String> {
    read_document(&resolve(&workspace(state, session_id)?, path)?)
}

#[tauri::command(async)]
pub(super) fn chat_file(
    state: tauri::State<'_, AppState>,
    session_id: String,
    path: String,
    reveal: bool,
) -> Result<Value, String> {
    if !reveal {
        return preview(&state, &session_id, &path);
    }
    let target = resolve(&workspace(&state, &session_id)?, &path)?;
    tauri_plugin_opener::reveal_item_in_dir(target)
        .map_err(|_| "无法在文件资源管理器中定位文件。")?;
    Ok(Value::Null)
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Dir(PathBuf);
    impl Dir {
        fn setup() -> Self {
            let path = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
            fs::create_dir_all(path.join("docs")).unwrap();
            Self(path)
        }
    }
    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn document_preview_limits_the_entire_file_and_returns_only_utf8_and_name() {
        let dir = Dir::setup();
        for ext in ["md", "MDX", "markdown", "txt", "rst", "csv"] {
            let name = format!("测 试.{ext}");
            let path = dir.0.join("docs").join(&name);
            fs::write(&path, "第一行\n第二行").unwrap();
            for raw in [path.to_string_lossy().to_string(), format!("./docs/{name}")] {
                let target = resolve(&dir.0, &raw).unwrap();
                assert_eq!(
                    read_document(&target).unwrap(),
                    json!({"name":name,"text":"第一行\n第二行"})
                );
            }
            #[cfg(windows)]
            {
                let raw = format!("/{}", path.to_string_lossy().replace('\\', "/"));
                assert_eq!(resolve(&dir.0, &raw).unwrap(), path.canonicalize().unwrap());
            }
        }
        let path = dir.0.join("docs/table.txt");
        fs::write(&path, vec![b'a'; LIMIT as usize]).unwrap();
        let resolved = resolve(&dir.0, "docs/table.txt").unwrap();
        assert_eq!(
            read_document(&resolved).unwrap()["text"]
                .as_str()
                .unwrap()
                .len(),
            LIMIT as usize
        );
        for invalid in [
            vec![b'a'; LIMIT as usize + 1],
            vec![0],
            vec![255],
            vec![0x1b],
        ] {
            fs::write(&path, invalid).unwrap();
            assert!(read_document(&resolved).is_err());
        }
    }

    #[test]
    fn remote_file_never_returns_unbound_hidden_sensitive_or_non_document_data() {
        let dir = Dir::setup();
        let root = &dir.0;
        let state = AppState::new(root.join("settings.json"));
        fs::write(root.join("visible.md"), "inside").unwrap();
        assert!(preview(&state, "unknown", "visible.md").is_err());
        for name in [
            ".env.txt",
            "auth.txt",
            "private-key.txt",
            "APIKey.csv",
            "Secrets.MD",
            "token.txt",
            "passwords.txt",
            "credentials.txt",
        ] {
            fs::write(root.join(name), "unavailable").unwrap();
            assert!(resolve(root, name).is_err());
        }
        fs::create_dir_all(root.join(".private")).unwrap();
        fs::write(root.join(".private/inside.md"), "hidden").unwrap();
        for bad in [
            ".private/inside.md",
            "docs/../visible.md",
            "//server/share/a.txt",
            r"\\?\C:\work\a.txt",
            "visible.md:stream.txt",
            "CON.txt",
            "outside.txt",
            "docs",
        ] {
            assert!(resolve(root, bad).is_err(), "{bad}");
        }
        let other = Dir::setup();
        let path = other.0.join("outside.md");
        fs::write(&path, "outside").unwrap();
        assert!(resolve(root, path.to_str().unwrap()).is_err());
        fs::hard_link(&path, root.join("linked.md")).unwrap();
        assert!(read_document(&resolve(root, "linked.md").unwrap()).is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&other.0, root.join("alias")).unwrap();
            assert!(resolve(root, "alias/outside.md").is_err());
            std::os::unix::fs::symlink(&path, root.join("alias.md")).unwrap();
            assert!(resolve(root, "alias.md").is_err());
        }
        for name in [
            "script.ps1",
            "script.exe",
            "image.png",
            "config.json",
            "private.pem",
            "data.pdf",
        ] {
            fs::write(root.join(name), "file").unwrap();
            assert!(read_document(&root.join(name)).is_err());
        }
    }
}
