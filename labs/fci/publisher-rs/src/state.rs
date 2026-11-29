use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

pub const VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    Snapshot,
    Streaming,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Snapshot,
    Changes,
}

/// A file that was durably prepared but not yet confirmed in OneLake.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Pending {
    pub seq: u64,
    pub kind: Kind,
    pub sha256: String,
    pub size: u64,
    pub rows: u64,
    #[serde(default)]
    pub through_lsn: Option<String>,
    #[serde(default)]
    pub last_key: Option<Vec<String>>,
    #[serde(default)]
    pub snapshot_done: bool,
    #[serde(default)]
    pub reconcile_until: Option<String>,
    #[serde(default)]
    pub reconciling_after: bool,
    #[serde(default)]
    pub last_commit_utc: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct State {
    pub version: u32,
    pub target: String,
    pub table: String,
    pub capture_instance: String,
    pub signature: String,
    pub ddl_count: i64,
    pub phase: Phase,
    /// Snapshot start LSN: CDC replay begins after it.
    pub l0: String,
    #[serde(default)]
    pub snapshot_last_key: Option<Vec<String>>,
    #[serde(default)]
    pub reconcile_until: Option<String>,
    #[serde(default)]
    pub reconciling: bool,
    pub committed_lsn: String,
    pub next_seq: u64,
    #[serde(default)]
    pub metadata_published: bool,
    #[serde(default)]
    pub pending: Option<Pending>,
    #[serde(default)]
    pub stopped_reason: Option<String>,
    /// Set by `resume` to accept DDL recorded while the table was stopped.
    #[serde(default)]
    pub accept_ddl: bool,
}

pub struct Store {
    state: PathBuf,
    pending: PathBuf,
}

fn sanitize(s: &str) -> String {
    s.chars().map(|c| if c.is_ascii_alphanumeric() || "._-".contains(c) { c } else { '_' }).collect()
}

/// Writes a file through a temporary name, flushes it to disk and renames it into place.
pub fn atomic_write(path: &Path, bytes: &[u8]) -> Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut f = File::create(&tmp).with_context(|| format!("cannot create {}", tmp.display()))?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path).with_context(|| format!("cannot replace {}", path.display()))?;
    Ok(())
}

impl Store {
    pub fn new(dir: &Path, table: &str) -> Result<Store> {
        fs::create_dir_all(dir).with_context(|| format!("cannot create state dir {}", dir.display()))?;
        let base = sanitize(table);
        Ok(Store { state: dir.join(format!("{base}.state.json")), pending: dir.join(format!("{base}.pending.parquet")) })
    }

    pub fn load(&self) -> Result<Option<State>> {
        match fs::read(&self.state) {
            Ok(b) => Ok(Some(serde_json::from_slice(&b).with_context(|| format!("corrupt {}", self.state.display()))?)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    pub fn save(&self, s: &State) -> Result<()> {
        atomic_write(&self.state, &serde_json::to_vec_pretty(s)?)
    }

    pub fn write_pending(&self, bytes: &[u8]) -> Result<()> {
        atomic_write(&self.pending, bytes)
    }

    pub fn read_pending(&self) -> Result<Vec<u8>> {
        fs::read(&self.pending).with_context(|| format!("cannot read {}", self.pending.display()))
    }

    pub fn remove_pending(&self) {
        let _ = fs::remove_file(&self.pending);
    }

    pub fn remove_all(&self) -> Result<()> {
        for p in [&self.state, &self.pending] {
            match fs::remove_file(p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_round_trip_and_pending() {
        let dir = std::env::temp_dir().join(format!("cdcpub-test-{}", std::process::id()));
        let store = Store::new(&dir, "dbo.Orders").unwrap();
        assert!(store.load().unwrap().is_none());
        let s = State {
            version: VERSION,
            target: "t".into(),
            table: "dbo.Orders".into(),
            capture_instance: "dbo_Orders".into(),
            signature: "sig".into(),
            ddl_count: 0,
            phase: Phase::Snapshot,
            l0: "0".repeat(20),
            snapshot_last_key: None,
            reconcile_until: None,
            reconciling: false,
            committed_lsn: "0".repeat(20),
            next_seq: 1,
            metadata_published: false,
            pending: Some(Pending {
                seq: 1,
                kind: Kind::Snapshot,
                sha256: "x".into(),
                size: 3,
                rows: 1,
                through_lsn: None,
                last_key: Some(vec!["5".into()]),
                snapshot_done: false,
                reconcile_until: None,
                reconciling_after: false,
                last_commit_utc: None,
            }),
            stopped_reason: None,
            accept_ddl: false,
        };
        store.save(&s).unwrap();
        store.write_pending(b"abc").unwrap();
        let back = store.load().unwrap().unwrap();
        assert_eq!(back.pending.unwrap().last_key.unwrap(), vec!["5".to_string()]);
        assert_eq!(store.read_pending().unwrap(), b"abc");
        store.remove_all().unwrap();
        assert!(store.load().unwrap().is_none());
        let _ = fs::remove_dir_all(dir);
    }
}
