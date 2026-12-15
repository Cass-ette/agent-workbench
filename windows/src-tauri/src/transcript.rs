//! Read-only Codex rollout for one verified, running terminal.
use chrono::DateTime;
use serde::Serialize;
use serde_json::Value;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::SystemTime;
use uuid::Uuid;

// An image-bearing user item may contain a 20 MiB image as base64 plus
// its client receipt. Only the public text and receipt are kept in memory.
const TAIL_BYTES: u64 = 32 * 1024 * 1024;
const MAX_LINE: usize = 2 * 1024 * 1024;
const MAX_TEXT: usize = 16_384;
const MAX_MESSAGES: usize = 200;
const INVALID: &str = "无法确认 Codex 会话记录";

#[derive(Clone, Debug, PartialEq, Serialize)]
pub(crate) struct Message {
    pub id: String,
    pub role: String,
    pub text: String,
    pub timestamp: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub(crate) struct Snapshot {
    pub phase: String,
    pub messages: Vec<Message>,
    pub last_activity: Option<f64>,
    pub received_inputs: Vec<String>,
}

impl Default for Snapshot {
    fn default() -> Self {
        Self {
            phase: "unknown".into(),
            messages: Vec::new(),
            last_activity: None,
            received_inputs: Vec::new(),
        }
    }
}

fn open_rollout(path: &Path) -> io::Result<File> {
    if !fs::symlink_metadata(path)?.is_file() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let file = options.open(path)?;
    let meta = file.metadata()?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
    }
    if !meta.is_file() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    Ok(file)
}

fn header(file: &mut File) -> io::Result<(Value, Vec<u8>)> {
    file.rewind()?;
    let mut line = Vec::new();
    BufReader::new(file.take(MAX_LINE as u64 + 1)).read_until(b'\n', &mut line)?;
    if line.last() != Some(&b'\n') {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut row: Value = serde_json::from_slice(&line)?;
    if row["type"] != "session_meta" {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok((row["payload"].take(), line))
}

pub(crate) fn metadata(path: &Path) -> Option<(String, PathBuf)> {
    let (meta, _) = header(&mut open_rollout(path).ok()?).ok()?;
    let id = meta["id"].as_str()?;
    let cwd = meta["cwd"].as_str()?;
    if Uuid::parse_str(id).ok()?.to_string() != id || cwd.is_empty() {
        return None;
    }
    Some((id.into(), cwd.into()))
}

#[derive(Default)]
pub(crate) struct Reader {
    path: PathBuf,
    session: String,
    offset: u64,
    modified: Option<SystemTime>,
    prefix: Vec<u8>,
    suffix: Vec<u8>,
    last_source: Option<&'static str>,
    turn: Option<String>,
    snapshot: Snapshot,
}

impl Reader {
    pub(crate) fn finished_turn(&self) -> Option<&str> {
        matches!(
            self.snapshot.phase.as_str(),
            "completed" | "interrupted" | "failed"
        )
        .then_some(self.turn.as_deref())
        .flatten()
    }
    pub(crate) fn read(&mut self, path: &Path, session_id: &str) -> Result<Snapshot, String> {
        if self.advance(path, session_id).is_err() {
            *self = Self::default();
            return Err(INVALID.to_owned());
        }
        Ok(self.snapshot.clone())
    }

    fn advance(&mut self, path: &Path, session_id: &str) -> io::Result<()> {
        let mut file = open_rollout(path)?;
        let meta = file.metadata()?;
        let size = meta.len();
        let modified = meta.modified().ok();
        let reset = self.offset == 0
            || self.path != path
            || self.session != session_id
            || size < self.offset
            || size - self.offset > TAIL_BYTES
            || (size == self.offset && self.modified != modified)
            || !self.matches_checkpoints(&mut file)?;
        if reset {
            let (meta, line) = header(&mut file)?;
            if session_id.is_empty()
                || meta["id"].as_str() != Some(session_id)
                || size < line.len() as u64
            {
                return Err(io::ErrorKind::InvalidData.into());
            }
            *self = Self {
                path: path.to_owned(),
                session: session_id.to_owned(),
                offset: line.len() as u64,
                prefix: line[..line.len().min(4096)].to_vec(),
                suffix: line[line.len().saturating_sub(128)..].to_vec(),
                ..Self::default()
            };
        }
        self.modified = modified;
        if self.offset == size {
            return Ok(());
        }
        // Include one byte before the tail to distinguish a full line from a mid-record cut.
        let start = self.offset.max(size.saturating_sub(TAIL_BYTES + 1));
        file.seek(SeekFrom::Start(start))?;
        let mut bytes = vec![0; (size - start) as usize];
        file.read_exact(&mut bytes)?;
        let mut cursor = 0;
        for line in bytes.split_inclusive(|b| *b == b'\n') {
            // Retry an unfinished record from the same byte position, even mid UTF-8.
            if line.last() != Some(&b'\n') {
                break;
            }
            if (cursor > 0 || start == self.offset)
                && (line.len() <= MAX_LINE + 1
                    || [&line[..256], &line[line.len() - 256..]]
                        .iter()
                        .any(|edge| edge.windows(9).any(|s| s == b"event_msg")))
            {
                if let Ok(row) = serde_json::from_slice::<Value>(line) {
                    self.consume(&row, start + cursor as u64)?;
                }
            }
            cursor += line.len();
        }
        if cursor > 0 {
            self.offset = start + cursor as u64;
            self.suffix = bytes[cursor.saturating_sub(128)..cursor].to_vec();
        }
        Ok(())
    }

    fn matches_checkpoints(&self, file: &mut File) -> io::Result<bool> {
        // A process may truncate and rewrite the same pathname between two polls.
        let mut bytes = [0; 4096];
        for (start, expected) in [
            (0, &self.prefix),
            (self.offset - self.suffix.len() as u64, &self.suffix),
        ] {
            file.seek(SeekFrom::Start(start))?;
            file.read_exact(&mut bytes[..expected.len()])?;
            if &bytes[..expected.len()] != expected.as_slice() {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn consume(&mut self, row: &Value, offset: u64) -> io::Result<()> {
        let payload = &row["payload"];
        let event = match row["type"].as_str() {
            Some("session_meta") => {
                if payload["id"].as_str() != Some(self.session.as_str()) {
                    return Err(io::ErrorKind::InvalidData.into());
                }
                return Ok(());
            }
            Some("event_msg") => true,
            Some("response_item") => false,
            _ => return Ok(()),
        };
        if !visible(row) || !visible(payload) {
            return Ok(());
        }
        let kind = payload["type"].as_str().unwrap_or_default();
        if event {
            let turn = payload["turn_id"].as_str();
            if self.turn.is_none()
                && matches!(
                    kind,
                    "task_complete" | "turn_complete" | "turn_aborted" | "turn_failed"
                )
            {
                self.turn = turn.map(String::from);
            }
            match kind {
                "task_started" | "turn_started" => {
                    self.turn = turn.map(String::from);
                    self.last_source = None;
                    self.snapshot.phase = "working".into();
                }
                _ if turn.is_some() && self.turn.is_some() && turn != self.turn.as_deref() => {
                    return Ok(());
                }
                "task_complete" | "turn_complete" => {
                    self.snapshot.phase = if payload["error"].is_object() {
                        "failed"
                    } else {
                        "completed"
                    }
                    .into();
                    self.last_source = None;
                }
                "turn_aborted" => self.snapshot.phase = "interrupted".into(),
                "turn_failed" => self.snapshot.phase = "failed".into(),
                "thread_rolled_back" => {
                    if let Some(n) = payload["num_turns"].as_u64().filter(|n| *n > 0) {
                        let messages = &mut self.snapshot.messages;
                        let start = messages
                            .iter()
                            .enumerate()
                            .rev()
                            .filter(|(_, msg)| msg.role == "user")
                            .nth(n.min(MAX_MESSAGES as u64 + 1) as usize - 1)
                            .map_or(0, |(index, _)| index);
                        messages.truncate(start);
                        self.snapshot.phase = "unknown".into();
                        self.turn = None;
                        self.last_source = None;
                    }
                }
                "item_completed" => {
                    let item = &payload["item"];
                    if visible(item)
                        && matches!(
                            item["type"].as_str(),
                            Some("user_message" | "UserMessage" | "userMessage")
                        )
                        && let Some(id) = item
                            .get("client_id")
                            .or_else(|| item.get("clientId"))
                            .and_then(Value::as_str)
                            .and_then(|id| Uuid::parse_str(id).ok())
                    {
                        self.snapshot.received_inputs.push(id.to_string());
                        if self.snapshot.received_inputs.len() > MAX_MESSAGES {
                            self.snapshot.received_inputs.remove(0);
                        }
                    }
                }
                "user_message" | "agent_message" => {}
                _ => return Ok(()),
            }
        }
        let timestamp = row["timestamp"]
            .as_str()
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|t| t.timestamp_millis() as f64 / 1000.0);
        if timestamp.is_some() {
            self.snapshot.last_activity = timestamp;
        }
        let Some((role, text)) = message(event, payload) else {
            return Ok(());
        };
        // The same message can be logged as an event and a response item.
        // Preserve repeated prompts emitted by the same source.
        let source = if !event {
            "response"
        } else if kind == "item_completed" {
            "item"
        } else {
            "event"
        };
        if self.last_source.is_some_and(|previous| previous != source)
            && self
                .snapshot
                .messages
                .last()
                .is_some_and(|msg| msg.role == role && msg.text == text)
        {
            self.last_source = None;
            return Ok(());
        }
        self.last_source = Some(source);
        self.snapshot.messages.push(Message {
            id: format!("{}:{offset}", self.session),
            role: role.into(),
            text,
            timestamp,
        });
        if self.snapshot.messages.len() > MAX_MESSAGES {
            self.snapshot.messages.remove(0);
        }
        Ok(())
    }
}

fn visible(value: &Value) -> bool {
    value["hidden"] != true
        && value["is_hidden"] != true
        && value["visibility"] != "hidden"
        && value["channel"] != "analysis"
        && (value["recipient"].is_null() || value["recipient"] == "all")
}

fn message(event: bool, payload: &Value) -> Option<(&str, String)> {
    let item = if event {
        payload.get("item").unwrap_or(payload)
    } else {
        if !payload["type"].is_null() && payload["type"] != "message" {
            return None;
        }
        payload
            .get("message")
            .filter(|m| m.is_object())
            .unwrap_or(payload)
    };
    if !visible(item) {
        return None;
    }
    let role = if event {
        match item["type"].as_str()? {
            "user_message" | "UserMessage" | "userMessage" => "user",
            "agent_message" | "AgentMessage" | "agentMessage" => "assistant",
            _ => return None,
        }
    } else {
        match item["role"].as_str()? {
            "user" => "user",
            "assistant" => "assistant",
            _ => return None,
        }
    };
    let content = item.get("content").or_else(|| item.get("message"))?;
    let text = match content {
        Value::String(s) => s.to_owned(),
        Value::Array(parts) => parts
            .iter()
            .filter(|p| {
                visible(p)
                    && matches!(
                        p["type"].as_str(),
                        Some("input_text" | "output_text" | "text" | "Text")
                    )
            })
            .filter_map(|p| p["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n"),
        _ => return None,
    };
    let text = text.trim();
    if text.is_empty()
        || (role == "user"
            && [
                "# AGENTS.md instructions",
                "<environment_context>",
                "<INSTRUCTIONS>",
                "<system-reminder>",
                "<skills_instructions>",
                "<turn_aborted>",
                "<subagent_notification>",
                "<permissions instructions>",
            ]
            .iter()
            .any(|prefix| text.starts_with(prefix)))
    {
        return None;
    }
    let text = if text.len() > MAX_TEXT {
        format!("{}…", &text[..text.floor_char_boundary(MAX_TEXT)])
    } else {
        text.to_owned()
    };
    Some((role, text))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    struct Log {
        path: PathBuf,
        id: String,
    }

    impl Log {
        fn new() -> Self {
            let id = Uuid::new_v4().to_string();
            let path = std::env::temp_dir().join(format!("rollout-{id}.jsonl"));
            let log = Self { path, id };
            fs::write(&log.path, log.header()).unwrap();
            log
        }

        fn header(&self) -> String {
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"{}\",\"cwd\":\"C:/project\"}}}}\n",
                self.id
            )
        }

        fn append(&self, bytes: impl AsRef<[u8]>) {
            OpenOptions::new()
                .append(true)
                .open(&self.path)
                .unwrap()
                .write_all(bytes.as_ref())
                .unwrap();
        }

        fn read(&self, reader: &mut Reader) -> Snapshot {
            reader.read(&self.path, &self.id).unwrap()
        }
    }

    impl Drop for Log {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.path);
        }
    }

    fn texts(snapshot: &Snapshot) -> Vec<&str> {
        snapshot.messages.iter().map(|m| m.text.as_str()).collect()
    }

    #[test]
    fn receipt_requires_a_visible_user_item_even_for_mirrored_rows() {
        let log = Log::new();
        let id = Uuid::new_v4().to_string();
        for (kind, hidden) in [
            ("AgentMessage", false),
            ("UserMessage", true),
            ("UserMessage", false),
        ] {
            let row = serde_json::json!({"type":"event_msg","payload":{"type":"item_completed","item":{
                "type":kind,"hidden":hidden,"client_id":id,"content":[{"type":"text","text":"同一条"}]}}});
            log.append(format!("{row}\n"));
        }
        assert_eq!(log.read(&mut Reader::default()).received_inputs, vec![id]);
    }

    #[test]
    fn incremental_read_de_duplicates_mirrored_rows_and_preserves_partial_utf8() {
        let log = Log::new();
        let mut reader = Reader::default();
        assert_eq!(
            metadata(&log.path),
            Some((log.id.clone(), PathBuf::from("C:/project")))
        );
        log.append(r#"{"type":"event_msg","payload":{"type":"task_started","turn_id":"A"}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"你好"}]}}
{"type":"event_msg","payload":{"type":"user_message","message":"你好"}}
{"type":"event_msg","payload":{"type":"agent_message","message":"处理中"}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"处理中"}]}}
{"type":"event_msg","payload":{"type":"task_complete","turn_id":"B"}}
"#);
        let final_line = "{\"type\":\"event_msg\",\"timestamp\":\"2026-01-01T00:00:00.123Z\",\"payload\":{\"type\":\"agent_message\",\"message\":\"答复\"}}\r\n";
        let (first, second) = final_line
            .as_bytes()
            .split_at(final_line.find('答').unwrap() + 1);
        log.append(first);
        let before = log.read(&mut reader);
        assert_eq!(before.phase, "working");
        assert_eq!(texts(&before), ["你好", "处理中"]);
        assert_eq!(before, log.read(&mut reader));
        log.append(second);
        log.append(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"A\"}}\n",
        );
        let after = log.read(&mut reader);
        assert_eq!(reader.finished_turn(), Some("A"));
        assert_eq!(texts(&after), ["你好", "处理中", "答复"]);
        assert_eq!(&after.messages[..2], before.messages.as_slice());
        assert_eq!(after.phase, "completed");
        assert_eq!(after.messages[2].timestamp, Some(1767225600.123));
        assert_eq!(after.last_activity, after.messages[2].timestamp);
        assert_eq!(after, log.read(&mut reader));
    }

    #[test]
    fn handoff_checks_latest_finished_turn_even_when_start_is_out_of_view() {
        let log = Log::new();
        let mut reader = Reader::default();
        log.append(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"a\"}}\n",
        );
        log.read(&mut reader);
        assert_eq!(reader.finished_turn(), Some("a"));
        log.append(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"b\"}}\n",
        );
        log.read(&mut reader);
        assert_eq!(reader.finished_turn(), None);
        log.append(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"turn_aborted\",\"turn_id\":\"b\"}}\n",
        );
        log.read(&mut reader);
        assert_eq!(reader.finished_turn(), Some("b"));
    }

    #[test]
    fn normalized_items_failure_interruption_and_rollback() {
        let log = Log::new();
        let mut reader = Reader::default();
        log.append(r#"{"type":"event_msg","payload":{"type":"turn_started"}}
{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"继续"}]}}}
{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"回答"}]}}}
{"type":"event_msg","payload":{"type":"turn_complete","error":{"message":"failed"}}}
"#);
        let first = log.read(&mut reader);
        assert_eq!(texts(&first), ["继续", "回答"]);
        assert_eq!(first.phase, "failed");
        log.append(
            r#"{"type":"event_msg","payload":{"type":"turn_started"}}
{"type":"event_msg","payload":{"type":"user_message","message":"继续"}}
{"type":"event_msg","payload":{"type":"turn_aborted"}}
"#,
        );
        assert_eq!(log.read(&mut reader).phase, "interrupted");
        log.append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"thread_rolled_back\",\"num_turns\":1}}\n");
        let restored = log.read(&mut reader);
        assert_eq!(restored.messages, first.messages);
        assert_eq!(restored.phase, "unknown");
    }

    #[test]
    fn large_image_event_keeps_only_public_text_and_receipt() {
        let log = Log::new();
        let token = Uuid::new_v4().to_string();
        let event = serde_json::json!({"type":"event_msg","payload":{"type":"item_completed",
            "item":{"type":"UserMessage","client_id":token,"content":[
            {"type":"image","url":"a".repeat(MAX_LINE+10)},{"type":"text","text":"📷 测试.png"}]}}});
        log.append(format!("{event}\n"));
        let snapshot = log.read(&mut Reader::default());
        assert_eq!(texts(&snapshot), ["📷 测试.png"]);
        assert_eq!(snapshot.received_inputs, [token]);
    }

    #[test]
    fn excludes_internal_rows_and_does_not_guess_status_from_text() {
        let log = Log::new();
        log.append(r##"{"type":"response_item","payload":{"role":"user","content":"# AGENTS.md instructions"}}
{"type":"response_item","payload":{"role":"user","content":"<environment_context>private</environment_context>"}}
{"type":"response_item","payload":{"role":"developer","content":"private"}}
{"type":"response_item","payload":{"role":"assistant","content":"private","hidden":true}}
{"type":"response_item","payload":{"type":"reasoning","role":"assistant","content":"private"}}
{"type":"response_item","payload":{"role":"assistant","channel":"analysis","content":"private"}}
{"type":"response_item","payload":{"role":"assistant","recipient":"shell","content":"private"}}
{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FunctionCallOutput","text":"private"}}}
{"type":"response_item","payload":{"role":"assistant","content":[{"type":"reasoning","text":"private"},{"type":"output_text","text":"需要审批？"}]}}
{"type":"event_msg","payload":{"type":"agent_reasoning","message":"private"}}
broken line
{"type":"response_item","payload":{"message":{"role":"user","content":"继续"}}}
"##);
        let snapshot = log.read(&mut Reader::default());
        assert_eq!(texts(&snapshot), ["需要审批？", "继续"]);
        assert_eq!(snapshot.phase, "unknown");
    }

    #[test]
    fn same_folder_and_replacements_never_mix_sessions() {
        let (a, b) = (Log::new(), Log::new());
        let mut reader = Reader::default();
        a.append(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\",\"message\":\"A\"}}\n",
        );
        assert_eq!(texts(&a.read(&mut reader)), ["A"]);
        assert!(reader.read(&b.path, &a.id).is_err());
        assert!(b.read(&mut reader).messages.is_empty());
        b.append(a.header());
        assert!(reader.read(&b.path, &b.id).is_err());
        assert_eq!(texts(&a.read(&mut reader)), ["A"]);
        fs::write(&a.path, a.header()).unwrap();
        assert!(a.read(&mut reader).messages.is_empty());
        fs::write(&a.path, b.header()).unwrap();
        assert!(reader.read(&a.path, &a.id).is_err());
        assert!(reader.snapshot.messages.is_empty());
    }

    #[test]
    fn bounded_cold_read_preserves_repeated_prompts_and_unicode_boundaries() {
        let log = Log::new();
        let mut reader = Reader::default();
        log.append(vec![b'x'; TAIL_BYTES as usize + 100]);
        log.append("\n");
        log.append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"again\"}}\n".repeat(220));
        let first = log.read(&mut reader);
        assert_eq!(first.messages.len(), MAX_MESSAGES);
        assert!(
            first
                .messages
                .windows(2)
                .all(|pair| pair[0].id != pair[1].id)
        );
        log.append(format!("{{\"type\":\"event_msg\",\"payload\":{{\"type\":\"agent_message\",\"message\":\"{}\"}}}}\n", "新".repeat(6000)));
        let after = log.read(&mut reader);
        assert_eq!(after.messages.len(), MAX_MESSAGES);
        let text = &after.messages.last().unwrap().text;
        assert!(text.ends_with("新…"));
        assert!(text.len() <= MAX_TEXT + '…'.len_utf8());
        assert_eq!(after, log.read(&mut reader));
    }
}
