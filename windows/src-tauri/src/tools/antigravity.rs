//! Translate the common editor into AGY's private MCP and plugin files.
//! Never run a server on import or save. The system CLI bypasses this module.
use super::{Item, atomic_write, copy_component, publish_directory};
use crate::agy::safe_path;
use serde_json::{Map, Value, json};
use std::{collections::BTreeSet, fs, path::Path};

pub(super) fn normalize(server: &mut Value) -> Result<(), String> {
    let fields = server.as_object_mut().ok_or("MCP 服务须为对象")?;
    if let Some(url) = fields.remove("serverUrl") {
        if fields.insert("url".into(), url).is_some() {
            return Err("url 与 serverUrl 只需填写一个".into());
        }
    }
    if let Some(disabled) = fields.remove("disabled") {
        let disabled = disabled.as_bool().ok_or("disabled 须为布尔值")?;
        if fields.insert("enabled".into(), json!(!disabled)).is_some() {
            return Err("enabled 与 disabled 只需填写一个".into());
        }
    }
    Ok(())
}

pub(super) fn native_server(
    mut fields: Map<String, Value>,
    transport: Option<Value>,
) -> Result<Value, String> {
    let local = fields.contains_key("command");
    let allowed = if local {
        ["command", "args", "env"]
    } else {
        ["url", "headers", "http_headers"]
    };
    if transport.is_some_and(|t| {
        if local {
            t != "stdio"
        } else {
            t != "http" && t != "streamable_http"
        }
    }) {
        return Err("Antigravity 支持本机 stdio 和远程 Streamable HTTP，请核对传输方式".into());
    }
    if let Some(key) = fields.keys().find(|key| !allowed.contains(&key.as_str())) {
        return Err(format!("Antigravity 不支持此 MCP 字段 {key}"));
    }
    if !local {
        let url = fields
            .remove("url")
            .ok_or("请输入 MCP 的 url 或 serverUrl")?;
        fields.insert("serverUrl".into(), url);
        if let Some(headers) = fields.remove("http_headers") {
            if fields.insert("headers".into(), headers).is_some() {
                return Err("headers 与 http_headers 只需填写一个".into());
            }
        }
    }
    Ok(Value::Object(fields))
}

fn object(path: &Path) -> Result<Map<String, Value>, String> {
    match fs::read(path) {
        Ok(data) => serde_json::from_slice(data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&data))
            .map_err(|_| {
                format!(
                    "Antigravity 的 {} 需要有效的 JSON 对象，已保留原文件",
                    path.file_name().unwrap_or_default().to_string_lossy()
                )
            }),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Map::new()),
        Err(_) => Err("无法读取 Antigravity 私有配置".into()),
    }
}

pub(super) fn plugin_marker(source: &Path) -> Result<&'static str, String> {
    for marker in [
        ".antigravity-plugin/plugin.json",
        ".gemini-plugin/plugin.json",
        "plugin.json",
    ] {
        let path = source.join(marker);
        if !safe_path(source, &path) {
            return Err("Antigravity 插件清单路径无效".into());
        }
        if path.is_file() {
            if !object(&path)?
                .get("name")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.trim().is_empty())
            {
                return Err("Antigravity 插件清单需要有效的 name".into());
            }
            return Ok(marker);
        }
    }
    Err("请选择含 .antigravity-plugin/plugin.json、.gemini-plugin/plugin.json 或 plugin.json 的目录".into())
}

fn install(component: &Path, target: &Path, item: &Item, name: &str) -> Result<(), String> {
    if item.kind == "plugin" {
        plugin_marker(component)?;
        return copy_component(component, target);
    }
    // Reuse the SKILL.md frontmatter name resolved on import.
    let slug = item
        .command
        .split_once(':')
        .map(|(_, s)| s)
        .unwrap_or(&item.slug);
    if slug.is_empty()
        || !slug
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        || !component.join("SKILL.md").is_file()
    {
        return Err("Antigravity 技能无效，请重新导入".into());
    }
    publish_directory(target, |stage| {
        let manifest = json!({"name":name,"version":"1.0.0","description":item.name});
        atomic_write(
            &stage.join(".antigravity-plugin/plugin.json"),
            manifest.to_string().as_bytes(),
        )?;
        copy_component(component, &stage.join("skills").join(slug))
    })
}

fn write_json(path: &Path, data: &impl serde::Serialize) -> Result<(), String> {
    atomic_write(
        path,
        &serde_json::to_vec_pretty(data).map_err(|_| "无法序列化 Antigravity 配置")?,
    )
}

pub(super) fn apply(
    root: &Path,
    home: &Path,
    servers: Map<String, Value>,
    items: &[Item],
) -> Result<(), String> {
    let config = home.join(".gemini/config");
    let plugins = config.join("plugins");
    let prefs_path = config.join("config.json");
    let mcp_path = config.join("mcp_config.json");
    let ownership = home.join(".workbench-mcp-names.json");
    let lock_path = home.join(".workbench-tools.lock");
    for path in [&plugins, &prefs_path, &mcp_path, &ownership, &lock_path] {
        if !safe_path(home, path) {
            return Err("Antigravity 私有工具路径无效".into());
        }
    }
    fs::create_dir_all(&config).map_err(|_| "无法创建 Antigravity 工具目录")?;
    // Concurrent SSH / desktop launches can target the same private profile.
    let lock = fs::File::options()
        .write(true)
        .create(true)
        .truncate(false)
        .open(lock_path)
        .map_err(|_| "无法打开 Antigravity 工具配置锁")?;
    lock.try_lock()
        .map_err(|_| "另一条会话正在更新 Antigravity 工具，请稍后重试")?;

    let mut mcp = object(&mcp_path)?;
    let mut prefs = object(&prefs_path)?;
    let current = mcp
        .entry("mcpServers")
        .or_insert(json!({}))
        .as_object_mut()
        .ok_or("Antigravity 的 mcpServers 须为对象")?;
    let states = prefs
        .entry("plugins")
        .or_insert(json!({}))
        .as_object_mut()
        .ok_or("Antigravity 的 plugins 须为对象")?;
    let owned: BTreeSet<String> = match fs::read(&ownership) {
        Ok(data) => {
            serde_json::from_slice(&data).map_err(|_| "工作台 MCP 名单损坏，已保留原配置")?
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => BTreeSet::new(),
        Err(_) => return Err("无法读取工作台 MCP 名单".into()),
    };
    if owned.iter().any(|name| !name.starts_with("workbench_")) {
        return Err("工作台 MCP 名单无效，已保留原配置".into());
    }
    let next: BTreeSet<_> = servers.keys().cloned().collect();
    for name in next.difference(&owned) {
        if current.contains_key(name) {
            return Err(format!(
                "Antigravity 已有同名 MCP 服务 {name}，请在工具设置中改名"
            ));
        }
    }
    let mut merged = current.clone();
    merged.retain(|name, _| !owned.contains(name));
    merged.extend(servers);

    let mut changed = false;
    for item in items {
        if !matches!(item.kind.as_str(), "plugin" | "skill")
            || !item
                .id
                .strip_prefix(&format!("{}-", item.kind))
                .is_some_and(|s| s.len() == 16 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        {
            return Err("Antigravity 组件标识无效".into());
        }
        let name = format!("workbench-{}", item.id);
        let component = root.join("components").join(&item.id);
        let target = plugins.join(&name);
        if !safe_path(root, &component) || !safe_path(home, &target) {
            return Err("Antigravity 组件路径无效".into());
        }
        if item.enabled && !target.exists() {
            install(&component, &target, item, &name)?;
        }
        if target.exists() {
            if !target.is_dir() {
                return Err("Antigravity 组件目录已被占用".into());
            }
            let state = states
                .entry(name)
                .or_insert(json!({}))
                .as_object_mut()
                .ok_or("Antigravity 插件状态须为对象")?;
            if state.get("enabled").and_then(Value::as_bool) != Some(item.enabled) {
                state.insert("enabled".into(), json!(item.enabled));
                changed = true;
            }
        }
    }
    if changed {
        write_json(&prefs_path, &prefs)?;
    }
    // Claim additions before publication, release removed names only after success.
    let pending: BTreeSet<_> = owned.union(&next).cloned().collect();
    if pending != owned {
        write_json(&ownership, &pending)?;
    }
    if merged != *current {
        *current = merged;
        write_json(&mcp_path, &mcp)?;
    }
    if pending != next {
        write_json(&ownership, &next)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::{apply, import_directory, save_settings};
    use std::path::PathBuf;

    struct Temp(PathBuf);
    impl Temp {
        fn new() -> Self {
            let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
            fs::create_dir_all(root.join("private/.gemini/config")).unwrap();
            Self(root)
        }
        fn paths(&self) -> (PathBuf, PathBuf, PathBuf) {
            let home = self.0.join("private");
            (
                self.0.join("tools/agy"),
                home.clone(),
                home.join(".gemini/config"),
            )
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn native_and_shared_fields_validate_before_saving() {
        let f = Temp::new();
        let (root, home, config) = f.paths();
        let valid = json!({"mcp_servers":{
            "local":{"command":"do-not-run","args":["x"],"env":{"MESSAGE":"工具"}},
            "off":{"serverUrl":"https://disabled.test","disabled":true},
            "remote":{"type":"streamable_http","url":"https://remote.test","http_headers":{"X-Test":"ok"}}
        }});
        save_settings(&root, "agy", &valid.to_string(), false, &[]).unwrap();
        let saved = fs::read(root.join("tools.json")).unwrap();
        for invalid in [
            json!({"x":{"url":"http://remote.test"}}),
            json!({"x":{"serverUrl":"https://demo.test","type":"sse"}}),
            json!({"x":{"serverUrl":"https://demo.test","url":"https://demo.test"}}),
            json!({"x":{"command":"bad","type":"http"}}),
            json!({"x":{"command":"bad","enabled":false,"disabled":true}}),
            json!({"x":{"command":"bad","disabled":1}}),
            json!({"x":{"url":"https://demo.test","http_headers":{},"headers":{}}}),
            json!({"x":{"url":"https://demo.test","bearer_token_env_var":"X"}}),
            json!({"screen":{"command":"bad"}}),
        ] {
            assert!(save_settings(&root, "agy", &invalid.to_string(), true, &[]).is_err());
        }
        assert_eq!(fs::read(root.join("tools.json")).unwrap(), saved);
        let path = config.join("mcp_config.json");
        assert!(!path.exists());
        apply(&root, &home, "agy").unwrap();
        assert_eq!(
            object(&path).unwrap()["mcpServers"],
            json!({
                "workbench_local":{"command":"do-not-run","args":["x"],"env":{"MESSAGE":"工具"}},
                "workbench_remote":{"serverUrl":"https://remote.test","headers":{"X-Test":"ok"}}
            })
        );
    }

    #[test]
    fn screen_and_services_merge_and_disable_without_overwriting_custom_entries() {
        let f = Temp::new();
        let (root, home, config) = f.paths();
        let path = config.join("mcp_config.json");
        let prior = json!({"other":true,"mcpServers":{"workbench_existing":{"command":"custom"}}});
        write_json(&path, &prior).unwrap();
        save_settings(&root, "agy", r#"{"existing":{"command":"no"}}"#, true, &[]).unwrap();
        assert!(apply(&root, &home, "agy").is_err());
        assert_eq!(Value::Object(object(&path).unwrap()), prior);
        save_settings(
            &root,
            "agy",
            r#"{"demo":{"serverUrl":"https://demo.test"}}"#,
            true,
            &[],
        )
        .unwrap();
        for _ in 0..2 {
            assert!(apply(&root, &home, "agy").unwrap().is_empty());
        }
        let active = object(&path).unwrap();
        assert_eq!(
            active["mcpServers"]["workbench_screen"]["args"],
            json!(["--screen-mcp"])
        );
        assert_eq!(
            active["mcpServers"]["workbench_demo"]["serverUrl"],
            "https://demo.test"
        );
        save_settings(&root, "agy", "{}", false, &[]).unwrap();
        apply(&root, &home, "agy").unwrap();
        assert_eq!(Value::Object(object(&path).unwrap()), prior);
        for malformed in ["[]", r#"{"mcpServers":false}"#, "not-json"] {
            fs::write(&path, malformed).unwrap();
            assert!(apply(&root, &home, "agy").is_err());
            assert_eq!(fs::read_to_string(&path).unwrap(), malformed);
        }
    }

    #[test]
    fn import_accepts_both_nested_plugin_manifests() {
        let f = Temp::new();
        let (root, home, config) = f.paths();
        for marker in [
            ".antigravity-plugin/plugin.json",
            ".gemini-plugin/plugin.json",
        ] {
            let source = f.0.join(marker.split_once('/').unwrap().0);
            write_json(&source.join(marker), &json!({"name":"local-demo"})).unwrap();
            let saved = import_directory(&root, "agy", &source, "plugin".into()).unwrap();
            let item = saved["items"].as_array().unwrap().last().unwrap();
            let id = item["id"].as_str().unwrap();
            save_settings(&root, "agy", "{}", false, &[]).unwrap();
            apply(&root, &home, "agy").unwrap();
            let installed = config.join("plugins").join(format!("workbench-{id}"));
            assert_eq!(
                object(&installed.join(marker)).unwrap()["name"],
                "local-demo"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn linked_private_config_is_rejected_before_any_writes() {
        let f = Temp::new();
        let (root, home, config) = f.paths();
        let outside = f.0.join("external");
        fs::rename(&config, &outside).unwrap();
        std::os::unix::fs::symlink(&outside, &config).unwrap();
        save_settings(&root, "agy", "{}", true, &[]).unwrap();
        assert!(apply(&root, &home, "agy").is_err());
        assert_eq!(fs::read_dir(outside).unwrap().count(), 0);
        assert!(!home.join(".workbench-mcp-names.json").exists());
    }

    #[test]
    fn native_plugins_and_wrapped_skills_keep_independent_switches() {
        let f = Temp::new();
        let (root, home, config) = f.paths();
        let plugin = f.0.join("demo");
        let skill = f.0.join("独立 技能");
        fs::create_dir_all(&plugin).unwrap();
        fs::create_dir_all(&skill).unwrap();
        fs::write(
            skill.join("SKILL.md"),
            "---\nname: probe\ndescription: demo\n---\nhello",
        )
        .unwrap();
        fs::write(plugin.join("plugin.json"), r#"{"name":" "}"#).unwrap();
        assert!(import_directory(&root, "agy", &plugin, "plugin".into()).is_err());
        fs::write(plugin.join("plugin.json"), "\u{feff}{\"name\":\"demo\"}").unwrap();
        import_directory(&root, "agy", &plugin, "plugin".into()).unwrap();
        import_directory(&root, "agy", &plugin, "plugin".into()).unwrap();
        let saved = import_directory(&root, "agy", &skill, "skill".into()).unwrap();
        assert_eq!(saved["items"].as_array().unwrap().len(), 2);
        assert!(
            saved["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["enabled"] == false)
        );
        apply(&root, &home, "agy").unwrap();
        let plugins = config.join("plugins");
        assert!(!plugins.exists());
        let prefs = config.join("config.json");
        write_json(
            &prefs,
            &json!({"theme":"dark","plugins":{"other":{"enabled":true}}}),
        )
        .unwrap();
        let id = saved["items"][0]["id"].as_str().unwrap();
        let plugin_name = format!("workbench-{id}");
        let skill_name = format!("workbench-{}", saved["items"][1]["id"].as_str().unwrap());
        save_settings(&root, "agy", "{}", false, &[]).unwrap();
        apply(&root, &home, "agy").unwrap();
        assert!(
            plugins
                .join(&skill_name)
                .join("skills/probe/SKILL.md")
                .is_file()
        );
        assert!(plugins.join(&plugin_name).join("plugin.json").is_file());
        assert_eq!(
            object(&prefs).unwrap()["plugins"][&plugin_name]["enabled"],
            true
        );
        save_settings(&root, "agy", "{}", false, &[id.to_owned()]).unwrap();
        apply(&root, &home, "agy").unwrap();
        let result = object(&prefs).unwrap();
        assert_eq!(result["theme"], "dark");
        assert_eq!(result["plugins"]["other"]["enabled"], true);
        assert_eq!(result["plugins"][&plugin_name]["enabled"], false);
        assert_eq!(result["plugins"][&skill_name]["enabled"], true);
        assert!(plugins.join(&plugin_name).is_dir());
    }
}
