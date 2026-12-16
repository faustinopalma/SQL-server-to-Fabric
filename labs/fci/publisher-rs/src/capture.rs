use crate::sql::Sql;
use crate::{info, warn};
use serde_json::{json, Value};
use std::time::Instant;

/// Seconds since the CDC capture job last finished a log scan (empty scans included) and the latency of that scan.
/// `sys.dm_cdc_log_scan_sessions` needs VIEW DATABASE STATE and is reset when the instance starts.
const QUERY: &str = "SELECT CONVERT(varchar(12), DATEDIFF(second, MAX(end_time), GETDATE())) AS age, \
     CONVERT(varchar(12), (SELECT TOP 1 latency FROM sys.dm_cdc_log_scan_sessions WHERE session_id > 0 ORDER BY end_time DESC)) AS lat \
     FROM sys.dm_cdc_log_scan_sessions WHERE session_id > 0";

/// On a readable AG secondary the capture job runs on the primary and the local scan sessions stay empty; the lag is
/// then the distance between the last redone commit and the newest source transaction in `cdc.lsn_time_mapping`.
/// Returns no row on a primary or a standalone database. Needs VIEW SERVER STATE; without it the probe is skipped.
const SECONDARY_QUERY: &str = "SELECT CONVERT(varchar(12), \
     DATEDIFF(second, (SELECT MAX(tran_end_time) FROM cdc.lsn_time_mapping), last_commit_time)) AS lag \
     FROM sys.dm_hadr_database_replica_states WHERE database_id = DB_ID() AND is_local = 1 AND is_primary_replica = 0";

/// Watches the capture job from the publisher side (requirement S4) and reports transitions once.
pub struct CaptureWatch {
    alert_s: i64,
    no_sessions_since: Option<Instant>,
    stalled: bool,
    failing: bool,
}

impl CaptureWatch {
    pub fn new(alert_s: u64) -> CaptureWatch {
        CaptureWatch { alert_s: alert_s as i64, no_sessions_since: None, stalled: false, failing: false }
    }

    pub fn check(&mut self, sql: &Sql) -> Value {
        let r = match sql.rows(QUERY) {
            Ok(r) => r,
            Err(e) => {
                if !self.failing {
                    warn!("capture.check_failed", "error": crate::log::chain(&e));
                    self.failing = true;
                }
                return json!({ "healthy": null, "error": crate::log::chain(&e) });
            }
        };
        self.failing = false;
        let num = |i: usize| r.first().and_then(|row| row[i].as_deref()).and_then(|v| v.trim().parse::<i64>().ok());
        let (age, lat) = (num(0), num(1));
        if age.is_none() {
            if let Ok(s) = sql.rows(SECONDARY_QUERY) {
                if let Some(row) = s.first() {
                    return self.check_secondary(row[0].as_deref().and_then(|v| v.trim().parse::<i64>().ok()));
                }
            }
        }
        let observed = match age {
            Some(_) => {
                self.no_sessions_since = None;
                0
            }
            None => self.no_sessions_since.get_or_insert_with(Instant::now).elapsed().as_secs() as i64,
        };
        // With no scan session since the instance started, count the time the publisher has observed none.
        let age_s = age.unwrap_or(observed).max(0);
        let lat_s = lat.unwrap_or(0);
        let stalled = age_s > self.alert_s || lat_s > self.alert_s;
        if stalled && !self.stalled {
            warn!("capture.stalled", "last_scan_age_s": age_s, "scan_latency_s": lat_s, "scan_sessions": age.is_some(),
                  "hint": "the CDC capture job is not keeping up; check SQL Server Agent and the cdc capture job (sys.sp_cdc_start_job)");
        } else if !stalled && self.stalled {
            info!("capture.recovered", "last_scan_age_s": age_s, "scan_latency_s": lat_s);
        }
        self.stalled = stalled;
        json!({ "healthy": !stalled, "last_scan_age_s": age_s, "scan_latency_s": lat_s, "scan_sessions": age.is_some() })
    }

    /// Readable secondary: the capture job is on the primary; judge it by how far CDC trails the redone commits.
    fn check_secondary(&mut self, lag: Option<i64>) -> Value {
        self.no_sessions_since = None;
        let lag_s = lag.unwrap_or(0).max(0);
        let stalled = lag_s > self.alert_s;
        if stalled && !self.stalled {
            warn!("capture.stalled", "role": "secondary", "cdc_lag_s": lag_s,
                  "hint": "CDC on the primary replica trails the replicated commits; check the capture job on the primary");
        } else if !stalled && self.stalled {
            info!("capture.recovered", "role": "secondary", "cdc_lag_s": lag_s);
        }
        self.stalled = stalled;
        json!({ "healthy": !stalled, "role": "secondary", "cdc_lag_s": lag_s })
    }
}

