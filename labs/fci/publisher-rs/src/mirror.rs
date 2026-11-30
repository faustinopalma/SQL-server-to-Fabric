use crate::auth::{TokenSource, FABRIC};
use crate::config::Config;
use crate::{info, warn};
use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use reqwest::blocking::Client;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Minimum time between two automatic `startMirroring` calls.
const START_INTERVAL: Duration = Duration::from_secs(300);

/// Watches the Open Mirroring item through the Fabric REST API.
/// After a capacity pause the item can report `Paused`, or `Running` with every table `Replicating`, and still ignore
/// new landing-zone files until replication is started again, so the publisher would keep writing files that Fabric
/// never applies.
pub struct MirrorWatch {
    http: Client,
    auth: Arc<TokenSource>,
    workspace_api: String,
    base: String,
    auto_start: bool,
    stale_s: i64,
    status: Option<String>,
    failing: bool,
    last_start: Option<Instant>,
    tables: BTreeMap<String, TableWatch>,
    endpoint: EndpointRefresh,
}

/// Asks the SQL analytics endpoint to sync its metadata after Fabric applies new changes. Without it the endpoint
/// syncs on its own schedule, which under sustained load fell several minutes behind the mirrored tables.
struct EndpointRefresh {
    every: Option<Duration>,
    id: Option<String>,
    lookup_failing: bool,
    last: Option<Instant>,
    /// `lastSyncDateTime` of every table when the last refresh was requested.
    synced: Vec<Option<DateTime<Utc>>>,
    busy: Arc<AtomicBool>,
    failing: Arc<AtomicBool>,
}

#[derive(Default)]
struct TableWatch {
    status: String,
    /// Earliest publish time seen by the watch that Fabric has not synced yet.
    unsynced_since: Option<DateTime<Utc>>,
    last_sync: Option<DateTime<Utc>>,
    /// When the watch last saw `lastSyncDateTime` change.
    sync_seen: Option<DateTime<Utc>>,
    stale: bool,
    stuck: bool,
}

/// A table is stuck when it has unapplied files older than `stale_s` and Fabric has not advanced its last sync for
/// `stale_s` either. Large tables that merge minutes apart keep advancing and are not restarted.
pub fn is_stuck(unsynced_s: Option<i64>, since_sync_change_s: i64, stale_s: i64) -> bool {
    unsynced_s.is_some_and(|s| s > stale_s) && since_sync_change_s > stale_s
}

pub fn is_guid(s: &str) -> bool {
    let parts: Vec<&str> = s.split('-').collect();
    parts.iter().map(|p| p.len()).eq([8, 4, 4, 4, 12]) && parts.iter().all(|p| p.chars().all(|c| c.is_ascii_hexdigit()))
}

fn parse_utc(v: Option<&Value>) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(v?.as_str()?).ok().map(|d| d.with_timezone(&Utc))
}

/// Advances the oldest unsynced publish time: it clears once Fabric has synced past it and then restarts from the
/// latest publish that is still newer than the last sync.
pub fn next_unsynced(
    since: Option<DateTime<Utc>>,
    published: Option<DateTime<Utc>>,
    synced: Option<DateTime<Utc>>,
) -> Option<DateTime<Utc>> {
    let pending = |p: DateTime<Utc>| synced.is_none_or(|s| p > s);
    match since {
        Some(t) if pending(t) => Some(t),
        _ => published.filter(|p| pending(*p)),
    }
}

impl MirrorWatch {
    /// Returns `None` when the watch is disabled or the landing zone does not identify the item by ID.
    pub fn new(cfg: &Config, item_root: &str) -> Result<Option<MirrorWatch>> {
        if cfg.publisher.mirror_watch_s == 0 {
            return Ok(None);
        }
        let mut parts = item_root.trim_matches('/').split('/');
        let (ws, item) = (parts.next().unwrap_or_default(), parts.next().unwrap_or_default());
        if !is_guid(ws) || !is_guid(item) {
            warn!("mirror.watch_disabled", "reason": "landing_zone must use the workspace and item IDs for the Fabric REST API");
            return Ok(None);
        }
        let http = Client::builder().timeout(Duration::from_secs(cfg.target.http_timeout_s)).build()?;
        let workspace_api = format!("{}/workspaces/{ws}", cfg.target.fabric_api.trim_end_matches('/'));
        let every = cfg.publisher.endpoint_refresh_s;
        Ok(Some(MirrorWatch {
            http,
            auth: Arc::new(TokenSource::new(&cfg.target.auth, cfg.target.client_id.clone(), FABRIC)?),
            base: format!("{workspace_api}/mirroredDatabases/{item}"),
            workspace_api,
            auto_start: cfg.publisher.mirror_auto_start,
            stale_s: cfg.publisher.mirror_stale_alert_s as i64,
            status: None,
            failing: false,
            last_start: None,
            tables: BTreeMap::new(),
            endpoint: EndpointRefresh {
                every: (every > 0).then(|| Duration::from_secs(every)),
                id: None,
                lookup_failing: false,
                last: None,
                synced: Vec::new(),
                busy: Arc::new(AtomicBool::new(false)),
                failing: Arc::new(AtomicBool::new(false)),
            },
        }))
    }

    /// Returns the SQL analytics endpoint ID of the mirrored database, read once from the item properties.
    fn endpoint_id(&mut self) -> Option<String> {
        if self.endpoint.id.is_none() {
            let r = self.auth.token().and_then(|token| {
                let r = self.http.get(&self.base).bearer_auth(token).send().context("Fabric API item request failed")?;
                let status = r.status().as_u16();
                let text = r.text().unwrap_or_default();
                if status == 401 {
                    self.auth.invalidate();
                }
                if !(200..300).contains(&status) {
                    bail!("Fabric API item request failed: HTTP {status} {}", text.chars().take(300).collect::<String>());
                }
                let v: Value = serde_json::from_str(&text).context("invalid JSON from Fabric API")?;
                match v.pointer("/properties/sqlEndpointProperties/id").and_then(Value::as_str) {
                    Some(id) if !id.is_empty() => Ok(id.to_string()),
                    _ => bail!("the mirrored database has no SQL analytics endpoint yet"),
                }
            });
            match r {
                Ok(id) => {
                    info!("endpoint.found", "sql_endpoint_id": id);
                    self.endpoint.id = Some(id);
                    self.endpoint.lookup_failing = false;
                }
                Err(e) => {
                    if !self.endpoint.lookup_failing {
                        warn!("endpoint.lookup_failed", "error": crate::log::chain(&e));
                        self.endpoint.lookup_failing = true;
                    }
                }
            }
        }
        self.endpoint.id.clone()
    }

    /// Requests `refreshMetadata` on the SQL analytics endpoint when a table's last sync moved since the previous
    /// request and `endpoint_refresh_s` has elapsed. The call runs on its own thread so a slow response cannot delay
    /// the lock keeper.
    fn refresh_endpoint(&mut self) -> Value {
        let Some(every) = self.endpoint.every else { return Value::Null };
        let synced: Vec<_> = self.tables.values().map(|w| w.last_sync).collect();
        let due = synced.iter().any(Option::is_some)
            && synced != self.endpoint.synced
            && self.endpoint.last.is_none_or(|t| t.elapsed() >= every)
            && !self.endpoint.busy.load(Ordering::SeqCst);
        if !due {
            return json!({ "requested": false });
        }
        let Some(id) = self.endpoint_id() else { return json!({ "requested": false, "error": "endpoint ID unknown" }) };
        self.endpoint.last = Some(Instant::now());
        self.endpoint.synced = synced;
        self.endpoint.busy.store(true, Ordering::SeqCst);
        let (http, auth) = (self.http.clone(), self.auth.clone());
        let (busy, failing) = (self.endpoint.busy.clone(), self.endpoint.failing.clone());
        let url = format!("{}/sqlEndpoints/{id}/refreshMetadata", self.workspace_api);
        let spawned = std::thread::Builder::new().name("endpoint-refresh".into()).spawn(move || {
            let started = Instant::now();
            let r = auth.token().and_then(|token| {
                let r = http.post(&url).bearer_auth(token).header("Content-Type", "application/json").body("{}").send()
                    .context("Fabric API refreshMetadata request failed")?;
                let status = r.status().as_u16();
                let text = r.text().unwrap_or_default();
                if status == 401 {
                    auth.invalidate();
                }
                if !(200..300).contains(&status) {
                    bail!("Fabric API refreshMetadata failed: HTTP {status} {}", text.chars().take(300).collect::<String>());
                }
                Ok((status, text))
            });
            let ms = started.elapsed().as_millis() as u64;
            match r {
                Ok((status, text)) => {
                    // 200 returns the per-table sync result; 202 means the refresh continues as a long-running operation.
                    let tables: BTreeMap<String, String> = serde_json::from_str::<Value>(&text).ok()
                        .and_then(|v| v["value"].as_array().cloned()).into_iter().flatten()
                        .map(|t| (t["tableName"].as_str().unwrap_or_default().to_string(), t["status"].as_str().unwrap_or_default().to_string()))
                        .collect();
                    info!("endpoint.refreshed", "http": status, "ms": ms, "tables": tables);
                    failing.store(false, Ordering::SeqCst);
                }
                Err(e) => {
                    if !failing.swap(true, Ordering::SeqCst) {
                        warn!("endpoint.refresh_failed", "ms": ms, "error": crate::log::chain(&e));
                    }
                }
            }
            busy.store(false, Ordering::SeqCst);
        });
        if spawned.is_err() {
            self.endpoint.busy.store(false, Ordering::SeqCst);
        }
        json!({ "requested": true })
    }

    fn post(&self, action: &str) -> Result<Value> {
        let token = self.auth.token()?;
        let r = self.http.post(format!("{}/{action}", self.base)).bearer_auth(token).header("Content-Length", "0").send()
            .with_context(|| format!("Fabric API {action} request failed"))?;
        let status = r.status().as_u16();
        let text = r.text().unwrap_or_default();
        if status == 401 {
            self.auth.invalidate();
        }
        if !(200..300).contains(&status) {
            bail!("Fabric API {action} failed: HTTP {status} {}", text.chars().take(300).collect::<String>());
        }
        Ok(if text.trim().is_empty() { Value::Null } else { serde_json::from_str(&text).context("invalid JSON from Fabric API")? })
    }

    /// Checks the item and table status. `may_start` is true only while this publisher holds the SQL lock.
    /// `published` maps `schema.table` to the worker status (with `last_publish_utc`).
    pub fn check(&mut self, may_start: bool, published: &BTreeMap<String, Value>) -> Value {
        let status = match self.post("getMirroringStatus") {
            Ok(v) => v["status"].as_str().unwrap_or_default().to_string(),
            Err(e) => {
                if !self.failing {
                    warn!("mirror.check_failed", "error": crate::log::chain(&e));
                    self.failing = true;
                }
                return json!({ "status": null, "error": crate::log::chain(&e) });
            }
        };
        if self.failing {
            info!("mirror.check_recovered", "status": status);
            self.failing = false;
        }
        if self.status.as_deref() != Some(status.as_str()) {
            let f = json!({ "from": self.status, "to": status });
            crate::log::event(if status == "Running" { "info" } else { "warn" }, "mirror.status", f);
            self.status = Some(status.clone());
        }
        let (tables, stuck) = match self.post("getTablesMirroringStatus") {
            Ok(v) => self.check_tables(&v, published),
            Err(e) => (json!({ "error": crate::log::chain(&e) }), Vec::new()),
        };
        let reason = match status.as_str() {
            "Paused" => Some("paused"),
            "Running" if !stuck.is_empty() => Some("tables_stuck"),
            _ => None,
        };
        let mut started = Value::Null;
        if let Some(reason) = reason {
            if self.auto_start && may_start && self.last_start.is_none_or(|t| t.elapsed() >= START_INTERVAL) {
                self.last_start = Some(Instant::now());
                match self.post("startMirroring") {
                    Ok(_) => {
                        info!("mirror.started", "previous": status, "reason": reason, "tables": stuck);
                        started = json!(true);
                    }
                    Err(e) => warn!("mirror.start_failed", "reason": reason, "error": crate::log::chain(&e)),
                }
            }
        }
        let endpoint = if may_start { self.refresh_endpoint() } else { Value::Null };
        json!({ "status": status, "started": started, "tables": tables, "endpoint_refresh": endpoint })
    }

    fn check_tables(&mut self, v: &Value, published: &BTreeMap<String, Value>) -> (Value, Vec<String>) {
        let now = Utc::now();
        let mut out = serde_json::Map::new();
        let mut stuck_tables = Vec::new();
        for t in v["data"].as_array().into_iter().flatten() {
            let name = format!("{}.{}", t["sourceSchemaName"].as_str().unwrap_or("dbo"), t["sourceTableName"].as_str().unwrap_or_default());
            let status = t["status"].as_str().unwrap_or_default().to_string();
            let synced = parse_utc(t.pointer("/metrics/lastSyncDateTime"));
            let pubd = published.iter().find(|(k, _)| k.eq_ignore_ascii_case(&name)).and_then(|(_, s)| parse_utc(s.get("last_publish_utc")));
            let w = self.tables.entry(name.clone()).or_default();
            if w.status != status {
                if status != "Replicating" || !w.status.is_empty() {
                    let f = json!({ "table": name, "from": w.status, "to": status });
                    crate::log::event(if status == "Replicating" { "info" } else { "warn" }, "mirror.table_status", f);
                }
                w.status = status.clone();
            }
            w.unsynced_since = next_unsynced(w.unsynced_since, pubd, synced);
            if w.sync_seen.is_none() || w.last_sync != synced {
                w.last_sync = synced;
                w.sync_seen = Some(now);
            }
            let unsynced_s = w.unsynced_since.map(|t| (now - t).num_seconds().max(0));
            let stale = unsynced_s.is_some_and(|s| s > self.stale_s);
            let since_sync_change_s = w.sync_seen.map_or(0, |t| (now - t).num_seconds().max(0));
            w.stuck = is_stuck(unsynced_s, since_sync_change_s, self.stale_s);
            if w.stuck {
                stuck_tables.push(name.clone());
            }
            if stale && !w.stale {
                warn!("mirror.table_stale", "table": name, "unsynced_s": unsynced_s, "last_sync_utc": synced.map(|d| d.to_rfc3339()),
                      "hint": "published files are not being applied; check the mirrored database status in Fabric");
            } else if !stale && w.stale {
                info!("mirror.table_caught_up", "table": name, "last_sync_utc": synced.map(|d| d.to_rfc3339()));
            }
            w.stale = stale;
            out.insert(name, json!({ "status": status, "last_sync_utc": synced.map(|d| d.to_rfc3339()), "unsynced_s": unsynced_s, "stuck": w.stuck }));
        }
        (Value::Object(out), stuck_tables)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(s: &str) -> Option<DateTime<Utc>> {
        Some(DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc))
    }

    #[test]
    fn recognizes_guids() {
        assert!(is_guid("12345678-0000-4000-8000-00000000abcd"));
        assert!(!is_guid("MyWorkspace"));
        assert!(!is_guid("12345678-0000-4000-8000-00000000abc"));
    }

    #[test]
    fn unsynced_time_tracks_the_oldest_unapplied_publish() {
        let (p1, p2, p3) = (t("2026-01-01T00:01:00Z"), t("2026-01-01T00:02:00Z"), t("2026-01-01T00:03:00Z"));
        // First publish after the last sync starts the clock.
        let s = next_unsynced(None, p1, t("2026-01-01T00:00:00Z"));
        assert_eq!(s, p1);
        // Later publishes keep the oldest unsynced time while Fabric does not advance (continuous load cannot hide a stall).
        assert_eq!(next_unsynced(s, p3, t("2026-01-01T00:00:00Z")), p1);
        // Fabric synced past p1 but not p3: the clock restarts from the latest publish.
        assert_eq!(next_unsynced(s, p3, p2), p3);
        // Everything synced.
        assert_eq!(next_unsynced(p3, p3, t("2026-01-01T00:03:30Z")), None);
        // A table that never synced is pending from its first publish.
        assert_eq!(next_unsynced(None, p1, None), p1);
    }

    #[test]
    fn stuck_needs_old_unsynced_files_and_no_sync_progress() {
        // Files unapplied for 15 minutes and no sync change for 15 minutes: stuck.
        assert!(is_stuck(Some(900), 900, 600));
        // A large table that merges every few minutes keeps advancing its last sync: not stuck.
        assert!(!is_stuck(Some(900), 240, 600));
        // Recent files only, or nothing pending: not stuck.
        assert!(!is_stuck(Some(120), 900, 600));
        assert!(!is_stuck(None, 900, 600));
    }
}
