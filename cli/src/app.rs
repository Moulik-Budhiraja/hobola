//! `tools` and `run`, which go to the running app through the Unix socket in
//! its data folder: one JSON request out, one JSON reply back.

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::time::Duration;

use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use crate::Failure;

const NOT_RUNNING: &str = "Hobola isn't running, so it can't make changes. Open Hobola and try again. Reading works without it: hobola search, recent, show, transcript, people.";

pub fn run(command: &str, arguments: &[String]) -> Result<Option<String>, Failure> {
    if command == "tools" {
        let reply = exchange(br#"{"list":true}"#)?;
        let tools = serde_json::from_slice::<Value>(&reply)
            .ok()
            .and_then(|v| v.get("tools").and_then(Value::as_array).cloned())
            .unwrap_or_default();
        return Ok(Some(tools.iter().map(describe).collect::<Vec<_>>().join("\n\n")));
    }
    let Some(tool) = arguments.first() else {
        return Err(Failure("Usage: hobola run <tool> [key=value ...]. hobola tools lists them.".into()));
    };
    let mut request = Map::new();
    request.insert("tool".into(), Value::String(tool.clone()));
    request.insert("arguments".into(), Value::Object(tool_arguments(&arguments[1..])?));
    let reply = exchange(Value::Object(request).to_string().as_bytes())?;
    let Some(object) = serde_json::from_slice::<Value>(&reply).ok().filter(Value::is_object) else {
        return Err(Failure("Hobola sent back something unreadable.".into()));
    };
    let text = object.get("text").and_then(Value::as_str).unwrap_or("").to_string();
    if object.get("isError").and_then(Value::as_bool) == Some(true) {
        return Err(Failure(text));
    }
    Ok(Some(text))
}

/// `key=value` pairs, or one JSON object. Values that read as JSON
/// (numbers, true, false) are taken as such, the rest as text.
fn tool_arguments(words: &[String]) -> Result<Map<String, Value>, Failure> {
    if words.len() == 1 && words[0].starts_with('{') {
        return match serde_json::from_str::<Value>(&words[0]) {
            Ok(Value::Object(object)) => Ok(object),
            _ => Err(Failure("Couldn't read the arguments as a JSON object.".into())),
        };
    }
    let mut out = Map::new();
    for word in words {
        let Some((key, value)) = word.split_once('=') else {
            return Err(Failure(format!("Arguments are key=value, like speaker=S2. \"{}\" has no =.", word)));
        };
        let key = key.trim_matches(|c| c == '-' || c == ' ').to_string();
        let value = match value {
            "true" => Value::Bool(true),
            "false" => Value::Bool(false),
            _ => match value.parse::<i64>() {
                Ok(n) => Value::from(n),
                Err(_) => Value::String(value.to_string()),
            },
        };
        out.insert(key, value);
    }
    Ok(out)
}

fn describe(tool: &Value) -> String {
    let name = tool.get("name").and_then(Value::as_str).unwrap_or("");
    let description = tool.get("description").and_then(Value::as_str).unwrap_or("");
    let schema = tool.get("inputSchema");
    let properties = schema.and_then(|s| s.get("properties")).and_then(Value::as_object);
    let required: Vec<&str> = schema
        .and_then(|s| s.get("required"))
        .and_then(Value::as_array)
        .map(|r| r.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let mut keys: Vec<&str> = properties.map(|p| p.keys().map(String::as_str).collect()).unwrap_or_default();
    keys.sort_by_key(|k| (!required.contains(k), *k));
    let arguments: Vec<String> =
        keys.iter().map(|k| if required.contains(k) { format!("{}=…", k) } else { format!("[{}=…]", k) }).collect();
    format!("{} {}\n  {}", name, arguments.join(" "), description)
}

/// In the data folder, or in the temporary folder when that path is too
/// long for a socket, as a deep test data folder's can be.
fn socket_path() -> PathBuf {
    let path = crate::data_dir().join("agent.sock");
    let text = crate::library::data_path(&path);
    if text.len() < 104 {
        return path;
    }
    let digest = Sha256::digest(text.as_bytes());
    let key: String = digest[..6].iter().map(|b| format!("{:02x}", b)).collect();
    PathBuf::from(format!("/tmp/hobola-{}-{}.sock", unsafe { libc::getuid() }, key))
}

fn exchange(request: &[u8]) -> Result<Vec<u8>, Failure> {
    let not_running = || Failure(NOT_RUNNING.into());
    let mut stream = UnixStream::connect(socket_path()).map_err(|_| not_running())?;
    stream.set_read_timeout(Some(Duration::from_secs(120))).ok();
    stream.write_all(request).and_then(|_| stream.write_all(b"\n")).map_err(|_| not_running())?;
    let mut reply = Vec::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let count = stream.read(&mut buffer).map_err(|_| not_running())?;
        if count == 0 {
            return Ok(reply);
        }
        if let Some(end) = buffer[..count].iter().position(|&c| c == b'\n') {
            reply.extend_from_slice(&buffer[..end]);
            return Ok(reply);
        }
        reply.extend_from_slice(&buffer[..count]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(list: &[&str]) -> Vec<String> {
        list.iter().map(|w| w.to_string()).collect()
    }

    #[test]
    fn arguments_read_as_key_values_or_json() {
        let pairs =
            tool_arguments(&words(&["source=S7", "into=Jeffrey Chen", "lines=5", "is_me=false", "--note=T4"])).unwrap();
        assert_eq!(pairs["source"], "S7");
        assert_eq!(pairs["into"], "Jeffrey Chen");
        assert_eq!(pairs["lines"], 5);
        assert_eq!(pairs["is_me"], false);
        assert_eq!(pairs["note"], "T4");
        let json = tool_arguments(&words(&[r#"{"note": "T4", "line": "L2"}"#])).unwrap();
        assert_eq!(json["note"], "T4");
        assert!(tool_arguments(&words(&["S7"])).is_err());
        assert!(tool_arguments(&words(&["{not json"])).is_err());
    }

    #[test]
    fn tools_list_required_arguments_first() {
        let tool: Value = serde_json::from_str(
            r#"{"name": "merge_speakers", "description": "Merges two speakers.",
                "inputSchema": {"properties": {"source": {}, "into": {}, "dry_run": {}}, "required": ["source", "into"]}}"#,
        )
        .unwrap();
        assert_eq!(describe(&tool), "merge_speakers into=… source=… [dry_run=…]\n  Merges two speakers.");
    }
}
