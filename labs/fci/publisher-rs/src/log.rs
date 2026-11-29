use serde_json::{json, Map, Value};
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;

static SINK: Mutex<Option<File>> = Mutex::new(None);

pub fn init(path: Option<&Path>) -> std::io::Result<()> {
    if let Some(p) = path {
        if let Some(dir) = p.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let f = OpenOptions::new().create(true).append(true).open(p)?;
        *SINK.lock().unwrap() = Some(f);
    }
    Ok(())
}

/// Writes one JSON line to stdout and to the log file.
pub fn event(level: &str, event: &str, fields: Value) {
    let mut m = Map::new();
    m.insert("ts".into(), json!(chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)));
    m.insert("level".into(), json!(level));
    m.insert("event".into(), json!(event));
    if let Value::Object(o) = fields {
        m.extend(o);
    }
    let line = Value::Object(m).to_string();
    println!("{line}");
    if let Ok(mut g) = SINK.lock() {
        if let Some(f) = g.as_mut() {
            let _ = writeln!(f, "{line}");
        }
    }
}

#[macro_export]
macro_rules! info {
    ($ev:expr) => { $crate::log::event("info", $ev, serde_json::json!({})) };
    ($ev:expr, $($t:tt)+) => { $crate::log::event("info", $ev, serde_json::json!({ $($t)+ })) };
}

#[macro_export]
macro_rules! warn {
    ($ev:expr) => { $crate::log::event("warn", $ev, serde_json::json!({})) };
    ($ev:expr, $($t:tt)+) => { $crate::log::event("warn", $ev, serde_json::json!({ $($t)+ })) };
}

#[macro_export]
macro_rules! error {
    ($ev:expr) => { $crate::log::event("error", $ev, serde_json::json!({})) };
    ($ev:expr, $($t:tt)+) => { $crate::log::event("error", $ev, serde_json::json!({ $($t)+ })) };
}

/// Formats an error chain on one line.
pub fn chain(e: &anyhow::Error) -> String {
    format!("{e:#}")
}
