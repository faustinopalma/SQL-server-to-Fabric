use crate::config::Config;
use crate::onelake::{sha256_hex, OneLake, Published};
use crate::output::{self, fatal, is_fatal, INSERT, UPSERT};
use crate::sql::{self, lsn, qi, qs, Sql, TableMeta, ZERO_LSN};
use crate::state::{Kind, Pending, Phase, State, Store, VERSION};
use crate::{error, fault, info, warn};
use anyhow::{bail, Context, Result};
use arrow_odbc::arrow::array::{Array, StringArray};
use arrow_odbc::arrow::compute::cast;
use arrow_odbc::arrow::datatypes::DataType;
use arrow_odbc::arrow::record_batch::RecordBatch;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub struct Shared {
    pub cfg: Config,
    pub lake: OneLake,
    pub stop: AtomicBool,
    pub lock_ok: AtomicBool,
    pub partner_done: AtomicBool,
    pub status: Mutex<BTreeMap<String, Value>>,
    pub capture: Mutex<Value>,
    pub mirror: Mutex<Value>,
}

enum Next {
    /// More work is ready immediately (snapshot chunk, recovered file).
    Now,
    /// A change batch was published; wait one batch window before the next read.
    Paced,
    /// Nothing to publish.
    Idle,
    /// Waiting for the SQL application lock.
    Blocked,
}

#[derive(Default)]
struct Stats {
    files: u64,
    rows: u64,
    bytes: u64,
    last_publish_utc: Option<String>,
    last_latency_ms: Option<i64>,
    last_error: Option<String>,
    node: Option<String>,
    started: Option<Instant>,
}

struct Worker {
    sh: Arc<Shared>,
    name: String,
    schema: String,
    table: String,
    store: Store,
    sql: Option<Sql>,
    meta: Option<TableMeta>,
    state: Option<State>,
    last_idle_save: Instant,
    stats: Stats,
}

pub fn sleep_unless_stopped(sh: &Shared, d: Duration) {
    let end = Instant::now() + d;
    while !sh.stop.load(Ordering::SeqCst) {
        let now = Instant::now();
        if now >= end {
            return;
        }
        std::thread::sleep((end - now).min(Duration::from_millis(200)));
    }
}

/// Runs one table until stop is requested, a fatal condition occurs, or (with `once`) the table is idle.
/// Returns false when the table stopped on a fatal condition.
pub fn run_table(sh: Arc<Shared>, schema: String, table: String, once: bool) -> bool {
    let name = format!("{schema}.{table}");
    let store = match Store::new(&sh.cfg.publisher.state_dir, &name) {
        Ok(s) => s,
        Err(e) => {
            error!("table.stopped", "table": name, "error": crate::log::chain(&e));
            return false;
        }
    };
    let mut w = Worker {
        sh: sh.clone(),
        name: name.clone(),
        schema,
        table,
        store,
        sql: None,
        meta: None,
        state: None,
        last_idle_save: Instant::now(),
        stats: Stats { started: Some(Instant::now()), ..Default::default() },
    };
    let window = Duration::from_millis(sh.cfg.publisher.batch_window_ms);
    let max_backoff = sh.cfg.publisher.max_backoff_s;
    let seed = std::collections::hash_map::RandomState::new();
    let mut backoff = 1u64;
    loop {
        if sh.stop.load(Ordering::SeqCst) {
            w.flush_idle();
            w.report();
            return true;
        }
        let r = w.step();
        match r {
            Ok(next) => {
                backoff = 1;
                w.stats.last_error = None;
                w.report();
                match next {
                    Next::Now => {}
                    Next::Paced | Next::Blocked => sleep_unless_stopped(&sh, window),
                    Next::Idle => {
                        if once {
                            w.flush_idle();
                            return true;
                        }
                        sleep_unless_stopped(&sh, window)
                    }
                }
            }
            Err(e) if is_fatal(&e) => {
                let msg = crate::log::chain(&e);
                error!("table.stopped", "table": name, "error": msg);
                w.mark_stopped(&msg);
                w.stats.last_error = Some(msg);
                w.report();
                return false;
            }
            Err(e) => {
                let msg = crate::log::chain(&e);
                let r = std::hash::BuildHasher::hash_one(&seed, Instant::now());
                let delay = jittered(backoff, r);
                warn!("table.retry", "table": name, "error": msg, "backoff_ms": delay.as_millis() as u64);
                w.stats.last_error = Some(msg);
                w.sql = None;
                w.meta = None;
                w.report();
                sleep_unless_stopped(&sh, delay);
                backoff = (backoff * 2).min(max_backoff);
            }
        }
    }
}

/// Equal jitter: half of the backoff is fixed, the other half random, so tables that failed together
/// do not retry in lockstep and a recovered endpoint is reached within one capped interval.
fn jittered(backoff_s: u64, r: u64) -> Duration {
    let ms = backoff_s.max(1) * 1000;
    Duration::from_millis(ms / 2 + r % (ms / 2 + 1))
}

fn last_string(b: &RecordBatch, col: &str) -> Result<String> {
    let a = cast(b.column_by_name(col).with_context(|| format!("{col} missing"))?, &DataType::Utf8)?;
    let s = a.as_any().downcast_ref::<StringArray>().unwrap();
    let i = s.len() - 1;
    if s.is_null(i) {
        return Err(fatal(format!("NULL key value in {col}")));
    }
    Ok(s.value(i).to_string())
}

fn lsn_column(b: &RecordBatch) -> Result<StringArray> {
    let a = cast(b.column_by_name("__lsn").context("__lsn missing")?, &DataType::Utf8)?;
    Ok(a.as_any().downcast_ref::<StringArray>().unwrap().clone())
}

fn parse_sql_time(s: &str) -> Option<chrono::DateTime<chrono::Utc>> {
    chrono::NaiveDateTime::parse_from_str(s.trim(), "%Y-%m-%dT%H:%M:%S%.f")
        .ok()
        .map(|n| n.and_utc())
}

impl Worker {
    fn sql(&self) -> &Sql {
        self.sql.as_ref().expect("connected")
    }

    fn st(&mut self) -> &mut State {
        self.state.as_mut().expect("state loaded")
    }

    fn step(&mut self) -> Result<Next> {
        if !self.sh.lock_ok.load(Ordering::SeqCst) {
            // Another process may advance the table while this one waits; reload state after the lock returns.
            self.state = None;
            return Ok(Next::Blocked);
        }
        if self.sql.is_none() {
            let s = Sql::connect(&self.sh.cfg)?;
            let node = sql::physical_node(&s)?;
            info!("sql.connected", "table": self.name, "node": node);
            self.stats.node = Some(node);
            self.sql = Some(s);
        }
        if self.meta.is_none() {
            self.meta = Some(self.load_meta()?);
        }
        if self.state.is_none() {
            self.state = Some(self.init_state()?);
        }
        let meta_sig = self.meta.as_ref().unwrap().signature();
        let st = self.state.as_ref().unwrap();
        if let Some(r) = &st.stopped_reason {
            bail!(fatal(format!("table was stopped earlier: {r}; fix the cause, then run resume or reload")));
        }
        if st.signature != meta_sig {
            return Err(fatal(format!(
                "captured columns or keys changed since the table was seeded (was {}, now {meta_sig}); run reload",
                st.signature
            )));
        }
        if st.pending.is_some() {
            self.recover_pending()?;
            return Ok(Next::Now);
        }
        self.check_ddl()?;
        if !self.state.as_ref().unwrap().metadata_published {
            self.publish_metadata()?;
        }
        match self.state.as_ref().unwrap().phase {
            Phase::Snapshot => self.snapshot_chunk(),
            Phase::Streaming => self.cdc_batch(),
        }
    }

    fn load_meta(&self) -> Result<TableMeta> {
        let all = sql::list_instances(self.sql())?;
        let mine: Vec<_> = all
            .into_iter()
            .filter(|i| i.schema.eq_ignore_ascii_case(&self.schema) && i.table.eq_ignore_ascii_case(&self.table))
            .collect();
        match mine.len() {
            0 => return Err(fatal(format!("{} has no CDC capture instance", self.name))),
            1 => {}
            n => {
                return Err(fatal(format!(
                    "{} has {n} capture instances; finish the capture-instance switch, then run reload",
                    self.name
                )))
            }
        }
        let m = sql::load_meta(self.sql(), &mine[0])?;
        let p = m.problems();
        if !p.is_empty() {
            return Err(fatal(format!("{}: {}", self.name, p.join("; "))));
        }
        Ok(m)
    }

    fn init_state(&self) -> Result<State> {
        let target = self.sh.lake.table_dir(&self.schema, &self.table);
        if let Some(s) = self.store.load()? {
            if s.target != target {
                return Err(fatal(format!("state file belongs to {}, not {target}", s.target)));
            }
            if s.version != VERSION {
                return Err(fatal(format!("unsupported state version {}", s.version)));
            }
            return Ok(s);
        }
        if self.sh.lake.head(&target)?.is_some() {
            return Err(fatal(format!(
                "landing folder for {} exists but there is no local state; run reload to rebuild it",
                self.name
            )));
        }
        let meta = self.meta.as_ref().unwrap();
        let ci = qs(&meta.inst.capture_instance);
        let r = self.sql().rows(&format!(
            "SELECT CONVERT(char(20), CASE WHEN x.mx IS NULL OR x.mx < x.dmn THEN x.dmn ELSE x.mx END, 2) AS l0, \
             CONVERT(char(20), x.mn, 2) AS mn FROM (SELECT sys.fn_cdc_get_max_lsn() AS mx, sys.fn_cdc_get_min_lsn({ci}) AS mn, \
             sys.fn_cdc_decrement_lsn(sys.fn_cdc_get_min_lsn({ci})) AS dmn) AS x"
        ))?;
        let mn = lsn(r[0][1].clone(), "min LSN")?;
        if mn == ZERO_LSN {
            bail!("capture instance {} is not ready", meta.inst.capture_instance);
        }
        let l0 = lsn(r[0][0].clone(), "snapshot LSN")?;
        let s = State {
            version: VERSION,
            target,
            table: self.name.clone(),
            capture_instance: meta.inst.capture_instance.clone(),
            signature: meta.signature(),
            ddl_count: meta.ddl_count,
            phase: Phase::Snapshot,
            l0: l0.clone(),
            snapshot_last_key: None,
            reconcile_until: None,
            reconciling: false,
            committed_lsn: l0.clone(),
            next_seq: 1,
            metadata_published: false,
            pending: None,
            stopped_reason: None,
            accept_ddl: false,
        };
        self.store.save(&s)?;
        info!("table.seeding", "table": self.name, "l0": l0, "keys": meta.keys);
        Ok(s)
    }

    fn mark_stopped(&mut self, msg: &str) {
        if let Some(st) = self.state.as_mut() {
            if st.stopped_reason.is_none() {
                st.stopped_reason = Some(msg.to_string());
                let st = st.clone();
                if let Err(e) = self.store.save(&st) {
                    error!("state.save_failed", "table": self.name, "error": crate::log::chain(&e));
                }
            }
        }
    }

    fn flush_idle(&mut self) {
        if let Some(st) = self.state.clone() {
            if st.pending.is_none() {
                let _ = self.store.save(&st);
            }
        }
    }

    fn report(&self) {
        let st = self.state.as_ref();
        let v = json!({
            "phase": st.map(|s| match s.phase { Phase::Snapshot => "snapshot", Phase::Streaming => "streaming" }),
            "committed_lsn": st.map(|s| s.committed_lsn.clone()),
            "next_seq": st.map(|s| s.next_seq),
            "reconciling": st.map(|s| s.reconciling),
            "pending": st.map(|s| s.pending.is_some()),
            "stopped_reason": st.and_then(|s| s.stopped_reason.clone()),
            "files": self.stats.files,
            "rows": self.stats.rows,
            "bytes": self.stats.bytes,
            "last_publish_utc": self.stats.last_publish_utc,
            "last_latency_ms": self.stats.last_latency_ms,
            "last_error": self.stats.last_error,
            "node": self.stats.node,
            "uptime_s": self.stats.started.map(|s| s.elapsed().as_secs()),
        });
        self.sh.status.lock().unwrap().insert(self.name.clone(), v);
    }

    fn check_ddl(&mut self) -> Result<()> {
        let oid = self.meta.as_ref().unwrap().inst.ct_object_id;
        let obj = qs(&format!("{}.{}", qi(&self.schema), qi(&self.table)));
        let r = self.sql().rows(&format!(
            "SELECT (SELECT CONVERT(bigint, COUNT(*)) FROM cdc.change_tables WHERE source_object_id = OBJECT_ID({obj})) AS n, \
             (SELECT CONVERT(bigint, COUNT(*)) FROM cdc.ddl_history WHERE object_id = {oid}) AS d"
        ))?;
        let n: i64 = r[0][0].clone().unwrap_or_default().parse()?;
        let d: i64 = r[0][1].clone().unwrap_or_default().parse()?;
        if n != 1 {
            return Err(fatal(format!("{} now has {n} capture instances", self.name)));
        }
        let (known, accept) = {
            let st = self.state.as_ref().unwrap();
            (st.ddl_count, st.accept_ddl)
        };
        if d != known {
            if self.sh.cfg.publisher.on_ddl == "stop" && !accept {
                return Err(fatal(format!(
                    "DDL recorded on {} (cdc.ddl_history entries {known} -> {d}); review the change, then run resume",
                    self.name
                )));
            }
            warn!("ddl.accepted", "table": self.name, "ddl_count": d);
            let st = self.st();
            st.ddl_count = d;
            st.accept_ddl = false;
            let st = st.clone();
            self.store.save(&st)?;
        } else if accept {
            let st = self.st();
            st.accept_ddl = false;
        }
        Ok(())
    }

    fn publish_metadata(&mut self) -> Result<()> {
        let lake = &self.sh.lake;
        let dir = lake.table_dir(&self.schema, &self.table);
        lake.ensure_dir(&format!("{}/{}.schema", lake.landing, self.schema))?;
        lake.ensure_dir(&dir)?;
        if !self.sh.partner_done.load(Ordering::SeqCst) {
            let major = self.sql().scalar("SELECT CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'))")?;
            let version = match major.as_deref() {
                Some("15") => "2019",
                Some("16") => "2022",
                Some("17") => "2025",
                _ => "unknown",
            };
            let partner = json!({
                "partnerName": self.sh.cfg.target.partner_name,
                "sourceInfo": { "sourceType": "SQL", "sourceVersion": version, "additionalInformation": {} }
            });
            lake.put_once(&format!("{}/_partnerEvents.json", lake.landing), partner.to_string().as_bytes(), false)?;
            self.sh.partner_done.store(true, Ordering::SeqCst);
        }
        let md = json!({ "keyColumns": self.meta.as_ref().unwrap().keys }).to_string();
        lake.put_once(&format!("{dir}/_metadata.json"), md.as_bytes(), true)?;
        let st = self.st();
        st.metadata_published = true;
        let st = st.clone();
        self.store.save(&st)?;
        info!("table.metadata_published", "table": self.name, "keys": self.meta.as_ref().unwrap().keys);
        Ok(())
    }

    fn publish_file(&self, seq: u64, bytes: &[u8]) -> Result<Published> {
        let dir = self.sh.lake.table_dir(&self.schema, &self.table);
        self.sh.lake.publish(&dir, &format!("{seq:020}.parquet"), bytes, &self.name)
    }

    fn commit(&mut self, p: Pending) -> Result<()> {
        let st = self.st();
        match p.kind {
            Kind::Snapshot => {
                st.snapshot_last_key = p.last_key.clone();
                if p.snapshot_done {
                    st.phase = Phase::Streaming;
                    st.committed_lsn = st.l0.clone();
                    st.reconciling = true;
                    st.reconcile_until = p.reconcile_until.clone();
                }
            }
            Kind::Changes => {
                st.committed_lsn = p.through_lsn.clone().context("pending change batch has no LSN")?;
                st.reconciling = p.reconciling_after;
            }
        }
        st.next_seq = p.seq + 1;
        st.pending = None;
        let st = st.clone();
        self.store.save(&st)?;
        fault::hit("after_commit", &self.name);
        self.store.remove_pending();
        self.last_idle_save = Instant::now();
        self.stats.files += 1;
        self.stats.rows += p.rows;
        self.stats.bytes += p.size;
        self.stats.last_publish_utc = Some(chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true));
        Ok(())
    }

    fn recover_pending(&mut self) -> Result<()> {
        let p = self.state.as_ref().unwrap().pending.clone().unwrap();
        let bytes = self.store.read_pending().map_err(|e| fatal(format!("pending file unreadable: {e:#}")))?;
        if sha256_hex(&bytes) != p.sha256 {
            return Err(fatal("pending file does not match the state file"));
        }
        let res = self.publish_file(p.seq, &bytes)?;
        let seq = p.seq;
        self.commit(p)?;
        info!("pending.recovered", "table": self.name, "seq": seq,
              "already_present": matches!(res, Published::AlreadyPresent));
        Ok(())
    }

    /// Durably stores the file and its pending record, publishes it, then commits the checkpoint.
    fn prepare_and_publish(&mut self, batch: &RecordBatch, mut p: Pending, kv: &[(&str, String)]) -> Result<(u64, u128)> {
        let bytes = output::encode(batch, kv)?;
        p.sha256 = sha256_hex(&bytes);
        p.size = bytes.len() as u64;
        p.rows = batch.num_rows() as u64;
        self.store.write_pending(&bytes)?;
        let st = self.st();
        st.pending = Some(p.clone());
        let st = st.clone();
        self.store.save(&st)?;
        fault::hit("after_pending", &self.name);
        let t = Instant::now();
        self.publish_file(p.seq, &bytes)?;
        let upload_ms = t.elapsed().as_millis();
        self.commit(p)?;
        Ok((bytes.len() as u64, upload_ms))
    }

    fn snapshot_chunk(&mut self) -> Result<Next> {
        let meta = self.meta.clone().unwrap();
        let st = self.state.clone().unwrap();
        let n = self.sh.cfg.publisher.snapshot_chunk_rows;
        let keys = meta.key_columns();
        let mut sel: Vec<String> = meta.columns.iter().map(sql::projection).collect();
        for (i, k) in keys.iter().enumerate() {
            sel.push(sql::key_text(k, &format!("__k{i}")));
        }
        let pred = match &st.snapshot_last_key {
            Some(lk) => format!(" WHERE {}", sql::keyset_predicate(&keys, lk)),
            None => String::new(),
        };
        let order = keys.iter().map(|k| qi(&k.name)).collect::<Vec<_>>().join(", ");
        let q = format!(
            "SELECT TOP ({n}) {} FROM {}.{}{pred} ORDER BY {order}",
            sel.join(", "),
            qi(&self.schema),
            qi(&self.table)
        );
        let t = Instant::now();
        let b = self.sql().query_one(&q)?;
        let read_ms = t.elapsed().as_millis();
        let rows = b.num_rows();
        let done = rows < n;
        let reconcile_until = if done {
            let m = self.sh.cfg.publisher.reconcile_margin_s;
            Some(
                self.sql()
                    .scalar(&format!("SELECT CONVERT(varchar(27), DATEADD(second, {m}, SYSDATETIME()), 121)"))?
                    .context("SYSDATETIME returned NULL")?,
            )
        } else {
            None
        };
        if rows == 0 {
            let st = self.st();
            st.phase = Phase::Streaming;
            st.committed_lsn = st.l0.clone();
            st.reconciling = true;
            st.reconcile_until = reconcile_until;
            let st = st.clone();
            self.store.save(&st)?;
            info!("snapshot.complete", "table": self.name, "files": st.next_seq - 1, "l0": st.l0);
            return Ok(Next::Now);
        }
        let last_key = (0..keys.len()).map(|i| last_string(&b, &format!("__k{i}"))).collect::<Result<Vec<_>>>()?;
        let names: Vec<String> = meta.columns.iter().map(|c| c.name.clone()).collect();
        let batch = output::snapshot_batch(&b, &names)?;
        let seq = st.next_seq;
        let p = Pending {
            seq,
            kind: Kind::Snapshot,
            sha256: String::new(),
            size: 0,
            rows: 0,
            through_lsn: None,
            last_key: Some(last_key),
            snapshot_done: done,
            reconcile_until,
            reconciling_after: false,
            last_commit_utc: None,
        };
        let kv = [
            ("publisher.table", self.name.clone()),
            ("publisher.kind", "snapshot".to_string()),
            ("publisher.seq", seq.to_string()),
            ("publisher.l0", st.l0.clone()),
        ];
        let (bytes, upload_ms) = self.prepare_and_publish(&batch, p, &kv)?;
        info!("snapshot.chunk", "table": self.name, "seq": seq, "rows": rows, "bytes": bytes,
              "read_ms": read_ms, "upload_ms": upload_ms);
        if done {
            info!("snapshot.complete", "table": self.name, "files": seq, "l0": st.l0);
        }
        Ok(Next::Now)
    }

    fn cdc_batch(&mut self) -> Result<Next> {
        let meta = self.meta.clone().unwrap();
        let st = self.state.clone().unwrap();
        let ci = qs(&meta.inst.capture_instance);
        let after = st.committed_lsn.clone();
        let r = self.sql().rows(&format!(
            "SELECT CONVERT(char(20), sys.fn_cdc_increment_lsn(0x{after}), 2) AS nx, \
             CONVERT(char(20), sys.fn_cdc_get_min_lsn({ci}), 2) AS mn, CONVERT(char(20), sys.fn_cdc_get_max_lsn(), 2) AS mx"
        ))?;
        let next = lsn(r[0][0].clone(), "next LSN")?;
        let min = lsn(r[0][1].clone(), "min LSN")?;
        let max = lsn(r[0][2].clone(), "max LSN")?;
        if min == ZERO_LSN {
            bail!("capture instance {} is not available", meta.inst.capture_instance);
        }
        if next < min {
            return Err(fatal(format!(
                "CDC retention gap: next LSN {next} is older than the retained minimum {min}; run reload"
            )));
        }
        if max < after {
            return Err(fatal(format!("CDC maximum LSN {max} is below the committed LSN {after}")));
        }
        if next > max {
            return Ok(Next::Idle);
        }
        let limit = self.sh.cfg.publisher.max_rows_per_file;
        let proj: Vec<String> = meta.columns.iter().map(sql::projection).collect();
        let ct = format!("cdc.{}", qi(&format!("{}_CT", meta.inst.capture_instance)));
        let query = |top: &str, filter: &str| {
            format!(
                "SELECT {top}CONVERT(char(20), __$start_lsn, 2) AS [__lsn], __$command_id AS [__cmd], \
                 CONVERT(char(20), __$seqval, 2) AS [__seq], __$operation AS [__op], {} FROM {ct} WHERE {filter} \
                 ORDER BY __$start_lsn, __$command_id, __$seqval, __$operation",
                proj.join(", ")
            )
        };
        let t = Instant::now();
        let raw = self.sql().query_one(&query(
            &format!("TOP ({}) ", limit + 1),
            &format!("__$start_lsn > 0x{after} AND __$start_lsn <= 0x{max}"),
        ))?;
        // Cleanup advances the low watermark before deleting rows, so a gap shows up here if rows vanished mid-read.
        let min2 = lsn(self.sql().scalar(&format!("SELECT CONVERT(char(20), sys.fn_cdc_get_min_lsn({ci}), 2)"))?, "min LSN")?;
        if next < min2 {
            return Err(fatal(format!("CDC retention gap during read: next LSN {next}, retained minimum {min2}; run reload")));
        }
        if raw.num_rows() == 0 {
            self.st().committed_lsn = max;
            if self.last_idle_save.elapsed() > Duration::from_secs(30) {
                let st = self.st().clone();
                self.store.save(&st)?;
                self.last_idle_save = Instant::now();
            }
            return Ok(Next::Idle);
        }
        let lsns = lsn_column(&raw)?;
        let (raw, through) = if raw.num_rows() <= limit {
            (raw, max)
        } else {
            let boundary = lsns.value(limit).to_string();
            let c = (0..limit).take_while(|&i| lsns.value(i) < boundary.as_str()).count();
            if c > 0 {
                (raw.slice(0, c), lsns.value(c - 1).to_string())
            } else {
                // One transaction larger than the file limit is published whole.
                (self.sql().query_one(&query("", &format!("__$start_lsn = 0x{boundary}")))?, boundary)
            }
        };
        let read_ms = t.elapsed().as_millis();
        let lsns = lsn_column(&raw)?;
        let first = lsns.value(0).to_string();
        let last = lsns.value(lsns.len() - 1).to_string();
        let mut reconciling_after = st.reconciling;
        let insert_marker = if self.sh.cfg.publisher.insert_marker == "upsert" {
            UPSERT
        } else if st.reconciling {
            let past = match &st.reconcile_until {
                Some(until) => {
                    self.sql()
                        .scalar(&format!(
                            "SELECT CASE WHEN sys.fn_cdc_map_lsn_to_time(0x{first}) > CONVERT(datetime2(7), {}, 121) THEN 1 ELSE 0 END",
                            qs(until)
                        ))?
                        .as_deref()
                        == Some("1")
                }
                None => true,
            };
            if past {
                reconciling_after = false;
                info!("snapshot.reconciled", "table": self.name, "first_lsn": first);
                INSERT
            } else {
                UPSERT
            }
        } else {
            INSERT
        };
        let times = self.sql().rows(&format!(
            "SELECT CONVERT(varchar(27), DATEADD(minute, -DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), sys.fn_cdc_map_lsn_to_time(0x{first})), 126) AS f, \
             CONVERT(varchar(27), DATEADD(minute, -DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), sys.fn_cdc_map_lsn_to_time(0x{last})), 126) AS l"
        ))?;
        let first_commit = times[0][0].as_deref().and_then(parse_sql_time);
        let last_commit = times[0][1].as_deref().and_then(parse_sql_time);
        let names: Vec<String> = meta.columns.iter().map(|c| c.name.clone()).collect();
        let t = Instant::now();
        let plan = output::change_plan(&raw, &meta.keys, insert_marker)?;
        let batch = output::change_batch(&raw, &names, &plan)?;
        let seq = st.next_seq;
        let p = Pending {
            seq,
            kind: Kind::Changes,
            sha256: String::new(),
            size: 0,
            rows: 0,
            through_lsn: Some(through.clone()),
            last_key: None,
            snapshot_done: false,
            reconcile_until: None,
            reconciling_after,
            last_commit_utc: last_commit.map(|t| t.to_rfc3339()),
        };
        let kv = [
            ("publisher.table", self.name.clone()),
            ("publisher.kind", "changes".to_string()),
            ("publisher.seq", seq.to_string()),
            ("publisher.after_lsn", after.clone()),
            ("publisher.through_lsn", through.clone()),
        ];
        let encode_start = t.elapsed().as_millis();
        let (bytes, upload_ms) = self.prepare_and_publish(&batch, p, &kv)?;
        let now = chrono::Utc::now();
        let latency = last_commit.map(|c| (now - c).num_milliseconds());
        let first_latency = first_commit.map(|c| (now - c).num_milliseconds());
        self.stats.last_latency_ms = latency;
        info!("batch.published", "table": self.name, "seq": seq, "source_rows": raw.num_rows(), "rows": batch.num_rows(),
              "bytes": bytes, "read_ms": read_ms, "convert_ms": encode_start, "upload_ms": upload_ms,
              "latency_ms": latency, "oldest_latency_ms": first_latency, "through_lsn": through,
              "upsert_inserts": insert_marker == UPSERT);
        Ok(Next::Paced)
    }
}

#[cfg(test)]
mod tests {
    use super::jittered;
    use std::time::Duration;

    #[test]
    fn jitter_stays_between_half_and_full_backoff() {
        for r in [0u64, 1, 7_499, 15_000, u64::MAX] {
            let d = jittered(30, r);
            assert!(d >= Duration::from_millis(15_000) && d <= Duration::from_millis(30_000), "{d:?}");
        }
        assert_ne!(jittered(8, 1), jittered(8, 2));
    }
}
