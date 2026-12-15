//! The desktop picker, drag target and paste handler provide local paths. A paired
//! device can only refer to its own completed uploads by ID (see remote.rs).
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{fs, io::Read, path::Path};

pub(super) const LIMIT: usize = 8;
const MAX_BYTES: u64 = 20 * 1024 * 1024;

fn inspect(path: &Path) -> Result<Option<&'static str>, String> {
    if !path.is_absolute() || path.to_string_lossy().chars().any(char::is_control) {
        return Err("请重新选择本机文件。".into());
    }
    let meta = fs::symlink_metadata(path).map_err(|_| "附件已移动或无法读取，请重新选择。")?;
    if !meta.is_file() || meta.len() > MAX_BYTES {
        return Err("仅支持不超过 20 MB 的普通文件。".into());
    }
    let extension = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if !matches!(extension.as_str(), "png" | "jpg" | "jpeg" | "webp") {
        return Ok(None);
    }
    let mut header = [0; 12];
    fs::File::open(path)
        .and_then(|mut file| file.read_exact(&mut header))
        .map_err(|_| "无法读取图片，请检查文件格式。")?;
    match extension.as_str() {
        "png" if header.starts_with(b"\x89PNG\r\n\x1a\n") => Ok(Some("image/png")),
        "jpg" | "jpeg" if header.starts_with(&[0xff, 0xd8, 0xff]) => Ok(Some("image/jpeg")),
        "webp" if header.starts_with(b"RIFF") && &header[8..] == b"WEBP" => Ok(Some("image/webp")),
        _ => Err("图片格式与扩展名不符，请重新选择。".into()),
    }
}

// Call only from explicit local selection. No preview URLs are accepted from
// the transcript, the model, or phone RPC. Resize in the renderer before storing.
#[tauri::command]
pub(super) async fn chat_attachment_preview(path: String) -> Result<Option<String>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let Some(mime) = inspect(Path::new(&path))? else {
            return Ok(None);
        };
        let mut bytes = Vec::new();
        fs::File::open(path)
            .and_then(|f| f.take(MAX_BYTES + 1).read_to_end(&mut bytes))
            .map_err(|_| "图片无法读取。")?;
        if bytes.len() as u64 > MAX_BYTES {
            return Err("图片超过 20 MB。".into());
        }
        Ok(Some(format!(
            "data:{mime};base64,{}",
            STANDARD.encode(bytes)
        )))
    })
    .await
    .map_err(|_| "无法预览附件。")?
}

/// Build the native Codex input and a separate, bounded public message label.
/// Include image names in the text because the terminal projection
/// deliberately does not read local paths or binary payloads out of history.
pub(super) fn prepare(
    prompt: &str,
    paths: &[String],
    queue: bool,
) -> Result<(Vec<Value>, String), String> {
    if paths.len() > LIMIT
        || (prompt.trim().is_empty() && paths.is_empty())
        || prompt.len() > 16384
        || prompt.contains('\0')
    {
        return Err("请检查消息内容，最多 16 KiB、8 个附件。".into());
    }
    let mut input = Vec::new();
    let mut wire = prompt.to_owned();
    let mut visible = prompt.to_owned();
    let mut image_bytes = 0;
    for (i, raw) in paths.iter().enumerate() {
        if paths[..i].contains(raw) {
            return Err("请移除重复的附件。".into());
        }
        let path = Path::new(raw);
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or("附件名称无效")?;
        let upload = name
            .get(..36)
            .is_some_and(|s| uuid::Uuid::parse_str(s).is_ok())
            && name.as_bytes().get(36) == Some(&b'-');
        let name = if upload { &name[37..] } else { name };
        let image = inspect(path)?.is_some();
        let label = format!("{} {name}", if image { "📷" } else { "📎" });
        if !visible.is_empty() {
            visible.push('\n');
        }
        visible.push_str(&label);
        if image {
            image_bytes += fs::metadata(path).map_err(|_| "图片无法读取。")?.len();
            if image_bytes > MAX_BYTES {
                return Err("单次消息的图片合计不得超过 20 MB。".into());
            }
            input.push(json!({"type":"localImage", "path":raw}));
        }
        if !wire.is_empty() {
            wire.push('\n');
        }
        if image {
            wire.push_str(&label);
        } else {
            wire.push_str("📎 ");
            wire.push_str(raw);
        }
    }
    if wire.len() > 16384 {
        return Err("消息与文件路径合计超过 16 KiB，请缩短文本。".into());
    }
    if !wire.trim().is_empty() {
        let mut text = json!({"type":"text","text":wire});
        if queue {
            text["text_elements"] = json!([]);
        }
        input.push(text);
    }
    Ok((input, visible))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn native_image_and_document_ref_are_distinct_from_transcript() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir_all(&root).unwrap();
        let image = root.join("图 1.png").to_str().unwrap().to_owned();
        let doc = root.join("表格.csv").to_str().unwrap().to_owned();
        fs::write(&image, b"\x89PNG\r\n\x1a\n1234").unwrap();
        fs::write(&doc, b"csv").unwrap();
        let (wire, text) = prepare("", &[image.clone(), doc.clone()], false).unwrap();
        assert_eq!(wire[0], json!({"type":"localImage","path":image}));
        assert_eq!(wire[1]["text"], format!("📷 图 1.png\n📎 {doc}"));
        assert_eq!(text, "📷 图 1.png\n📎 表格.csv");
        let (wire, _) = prepare("", std::slice::from_ref(&image), false).unwrap();
        assert_eq!(wire.len(), 2);
        assert_eq!(wire[1]["text"], "📷 图 1.png");
        let (wire, _) = prepare("检查", std::slice::from_ref(&image), true).unwrap();
        assert_eq!(wire[1]["text"], "检查\n📷 图 1.png");
        assert!(prepare("text", &[doc.clone(), doc.clone()], false).is_err());
        assert!(prepare("text", &vec![doc; 9], false).is_err());
        assert!(prepare("text", &["relative".into()], false).is_err());
        fs::write(&image, b"not a valid png").unwrap();
        assert!(prepare("text", &[image], false).is_err());
        fs::remove_dir_all(root).unwrap();
    }
}
