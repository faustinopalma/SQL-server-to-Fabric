mod auth;
mod capture;
mod config;
mod fault;
mod lock;
mod log;
mod mirror;
mod onelake;
mod output;
mod sql;
mod state;
mod worker;

use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand};
use config::Config;
use onelake::{sha256_hex, OneLake};
use serde_json::json;
use sql::Sql;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use worker::Shared;

#[derive(Parser)]
#[command(name = "cdc-publisher", version, about = "SQL Server CDC to Fabric Open Mirroring publisher")]
struct Cli {
    /// Path of the TOML configuration file.
    #[arg(short, long, default_value = "publisher.toml")]
    config: PathBuf,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Test SQL connectivity, CDC visibility, token acquisition and the landing zone.
    Check,
    /// List CDC capture instances, keys, columns and publishability.
    Inventory,
    /// Publish continuously (or until every table is idle with --once).
    Run {
        #[arg(long)]
        once: bool,
    },
    /// Show the last status snapshot and every table state.
    Status,
    /// Delete one table from the landing zone and local state so the next run reseeds it.
    Reload {
        /// Table as schema.table
        table: String,
        /// Seconds to wait for Fabric to drop the mirrored table.
        #[arg(long, default_value_t = 900)]
        wait_s: u64,
    },
    /// Clear a stopped table so the next run continues from its checkpoint.
    Resume {
        /// Table as schema.table
        table: String,
    },
}

const VERSION: &str = env!("CARGO_PKG_VERSION");

fn main() {
    let cli = Cli::parse();
    let code = match real_main(cli) {
        Ok(c) => c,
        Err(e) => {
            error!("publisher.failed", "error": log::chain(&e));
            1
        }
    };
    std::process::exit(code);
}

fn real_main(cli: Cli) -> Result<i32> {
    let cfg = Config::load(&cli.config)?;
    log::init(cfg.publisher.log_file.as_deref()).context("cannot open log file")?;
    match cli.cmd {
        Cmd::Check => check(&cfg),
        Cmd::Inventory => inventory(&cfg),
        Cmd::Run { once } => run(cfg, once),
        Cmd::Status => status(&cfg),
        Cmd::Reload { table, wait_s } => reload(&cfg, &table, wait_s),
        Cmd::Resume { table } => resume(&cfg, &table),
    }
}

fn lake(cfg: &Config) -> Result<(Arc<auth::TokenSource>, OneLake)> {
    let auth = Arc::new(auth::TokenSource::new(&cfg.target.auth, cfg.target.client_id.clone(), auth::STORAGE)?);
    let lake = OneLake::new(&cfg.target.landing_zone, auth.clone(), cfg.target.http_timeout_s)?;
    Ok((auth, lake))
}

fn split_table(t: &str) -> Result<(String, String)> {
    let (s, n) = t.split_once('.').context("table must be schema.table")?;
    Ok((s.to_string(), n.to_string()))
}

fn check(cfg: &Config) -> Result<i32> {
    let mut ok = true;
    let mut report = serde_json::Map::new();
    match Sql::connect(cfg) {
        Ok(s) => {
            let r = s.rows(
                "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS node, \
                 CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) AS server, \
                 CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')) AS version, DB_NAME() AS db, \
                 CONVERT(int, (SELECT is_cdc_enabled FROM sys.databases WHERE database_id = DB_ID())) AS cdc, \
                 SUSER_SNAME() AS login",
            )?;
            report.insert("sql".into(), json!({ "node": r[0][0], "server": r[0][1], "version": r[0][2], "database": r[0][3],
                                                "cdc_enabled": r[0][4].as_deref() == Some("1"), "login": r[0][5] }));
            match sql::list_instances(&s) {
                Ok(list) => {
                    let mut items = Vec::new();
                    for i in list {
                        let probe = s.exec(&format!("SELECT TOP (0) * FROM cdc.{}", sql::qi(&format!("{}_CT", i.capture_instance))));
                        if probe.is_err() {
                            ok = false;
                        }
                        items.push(json!({ "table": format!("{}.{}", i.schema, i.table), "capture_instance": i.capture_instance,
                                           "selected": cfg.selects(&i.schema, &i.table),
                                           "change_table_readable": probe.is_ok() }));
                    }
                    report.insert("capture_instances".into(), json!(items));
                }
                Err(e) => {
                    ok = false;
                    report.insert("capture_instances_error".into(), json!(log::chain(&e)));
                }
            }
            // Informational: a stalled capture job does not fail the check, the run loop keeps reporting it.
            report.insert("capture_job".into(), capture::CaptureWatch::new(cfg.publisher.capture_alert_s).check(&s));
        }
        Err(e) => {
            ok = false;
            report.insert("sql_error".into(), json!(log::chain(&e)));
        }
    }
    match lake(cfg) {
        Ok((auth, lake)) => match auth.token() {
            Ok(_) => {
                match mirror::MirrorWatch::new(cfg, &lake.item_root) {
                    Ok(Some(mut w)) => {
                        report.insert("mirror".into(), w.check(false, &BTreeMap::new()));
                    }
                    Ok(None) => {}
                    Err(e) => {
                        report.insert("mirror".into(), json!({ "error": log::chain(&e) }));
                    }
                }
                report.insert("token_expires_utc".into(), json!(auth.expiry().and_then(|e| chrono::DateTime::from_timestamp(e, 0)).map(|d| d.to_rfc3339())));
                match lake.head(&lake.landing) {
                    Ok(Some(h)) => {
                        report.insert("landing_zone".into(), json!({ "exists": true, "directory": h.is_dir }));
                    }
                    Ok(None) => {
                        ok = false;
                        report.insert("landing_zone".into(), json!({ "exists": false }));
                    }
                    Err(e) => {
                        ok = false;
                        report.insert("landing_zone_error".into(), json!(log::chain(&e)));
                    }
                }
            }
            Err(e) => {
                ok = false;
                report.insert("token_error".into(), json!(log::chain(&e)));
            }
        },
        Err(e) => {
            ok = false;
            report.insert("target_error".into(), json!(log::chain(&e)));
        }
    }
    report.insert("ok".into(), json!(ok));
    println!("{}", serde_json::to_string_pretty(&report)?);
    Ok(if ok { 0 } else { 2 })
}

fn inventory(cfg: &Config) -> Result<i32> {
    let s = Sql::connect(cfg)?;
    let mut out = Vec::new();
    for i in sql::list_instances(&s)? {
        let m = sql::load_meta(&s, &i)?;
        out.push(json!({
            "table": m.full_name(),
            "capture_instance": i.capture_instance,
            "start_lsn": i.start_lsn,
            "selected": cfg.selects(&i.schema, &i.table),
            "keys": m.keys,
            "ddl_history_entries": m.ddl_count,
            "columns": m.columns.iter().map(|c| json!({ "name": c.name, "type": sql::decl_type(c), "nullable": c.nullable,
                                                         "select": sql::projection(c) })).collect::<Vec<_>>(),
            "problems": m.problems(),
        }));
    }
    println!("{}", serde_json::to_string_pretty(&out)?);
    Ok(0)
}

fn status(cfg: &Config) -> Result<i32> {
    let dir = &cfg.publisher.state_dir;
    let last = std::fs::read(dir.join("status.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok());
    let mut tables = Vec::new();
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.to_string_lossy().ends_with(".state.json") {
                if let Ok(s) = serde_json::from_slice::<state::State>(&std::fs::read(&p)?) {
                    tables.push(json!({ "table": s.table, "phase": s.phase, "committed_lsn": s.committed_lsn,
                                        "next_seq": s.next_seq, "reconciling": s.reconciling,
                                        "pending_seq": s.pending.as_ref().map(|p| p.seq), "stopped_reason": s.stopped_reason }));
                }
            }
        }
    }
    println!("{}", serde_json::to_string_pretty(&json!({ "last_status": last, "state": tables }))?);
    Ok(0)
}

fn reload(cfg: &Config, table: &str, wait_s: u64) -> Result<i32> {
    let _lock = lock::LocalLock::acquire(&cfg.publisher.state_dir).context("stop the publisher before reload")?;
    let (schema, name) = split_table(table)?;
    let (_, lake) = lake(cfg)?;
    lake.delete_dir(&lake.table_dir(&schema, &name))?;
    info!("reload.landing_deleted", "table": table);
    let mirrored = format!("{}/Tables/{schema}/{name}", lake.item_root);
    let end = Instant::now() + Duration::from_secs(wait_s);
    while lake.head(&mirrored)?.is_some() {
        if Instant::now() > end {
            bail!("the mirrored table {table} still exists after {wait_s} s; run reload again later");
        }
        std::thread::sleep(Duration::from_secs(10));
    }
    state::Store::new(&cfg.publisher.state_dir, table)?.remove_all()?;
    info!("reload.ready", "table": table);
    Ok(0)
}

fn resume(cfg: &Config, table: &str) -> Result<i32> {
    let _lock = lock::LocalLock::acquire(&cfg.publisher.state_dir).context("stop the publisher before resume")?;
    let store = state::Store::new(&cfg.publisher.state_dir, table)?;
    let mut s = store.load()?.context("no state for this table")?;
    let reason = s.stopped_reason.take();
    s.accept_ddl = true;
    store.save(&s)?;
    info!("resume.ready", "table": table, "cleared_reason": reason);
    Ok(0)
}

struct LockKeeper {
    resource: String,
    conn: Option<Sql>,
    last: String,
}

impl LockKeeper {
    fn note(&mut self, ev: &str, f: serde_json::Value) {
        if self.last != ev {
            log::event(if ev == "lock.acquired" { "info" } else { "warn" }, ev, f);
            self.last = ev.to_string();
        }
    }

    /// Keeps a session-owned SQL application lock so that two publishers never write the same landing zone.
    fn maintain(&mut self, cfg: &Config, sh: &Shared) {
        if let Some(c) = self.conn.as_ref() {
            match c.scalar(&lock::applock_check_sql(&self.resource)) {
                Ok(Some(m)) if m == "Exclusive" => {
                    sh.lock_ok.store(true, Ordering::SeqCst);
                    return;
                }
                Ok(m) => self.note("lock.lost", json!({ "mode": m })),
                Err(e) => self.note("lock.connection_lost", json!({ "error": log::chain(&e) })),
            }
            sh.lock_ok.store(false, Ordering::SeqCst);
            self.conn = None;
        }
        let r = Sql::connect(cfg).and_then(|c| {
            let r = c.scalar(&lock::applock_sql(&self.resource))?;
            Ok((c, r))
        });
        match r {
            Ok((c, Some(r))) if r == "0" || r == "1" => {
                let node = sql::physical_node(&c).unwrap_or_default();
                self.note("lock.acquired", json!({ "node": node }));
                self.conn = Some(c);
                sh.lock_ok.store(true, Ordering::SeqCst);
            }
            Ok((_, r)) => {
                sh.lock_ok.store(false, Ordering::SeqCst);
                self.note("lock.busy", json!({ "result": r }));
            }
            Err(e) => {
                sh.lock_ok.store(false, Ordering::SeqCst);
                self.note("lock.unavailable", json!({ "error": log::chain(&e) }));
            }
        }
    }
}

fn discover(cfg: &Config) -> Result<Vec<(String, String)>> {
    let s = Sql::connect(cfg)?;
    let mut v: Vec<(String, String)> = sql::list_instances(&s)?
        .into_iter()
        .filter(|i| cfg.selects(&i.schema, &i.table))
        .map(|i| (i.schema, i.table))
        .collect();
    v.dedup();
    for t in &cfg.publisher.tables {
        if t != "*" && !v.iter().any(|(s, n)| format!("{s}.{n}").eq_ignore_ascii_case(t)) {
            warn!("table.not_captured", "table": t);
        }
    }
    Ok(v)
}

fn write_status(sh: &Shared) {
    let tables = sh.status.lock().unwrap().clone();
    let v = json!({
        "updated_utc": chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
        "pid": std::process::id(),
        "version": VERSION,
        "lock_held": sh.lock_ok.load(Ordering::SeqCst),
        "capture": sh.capture.lock().unwrap().clone(),
        "mirror": sh.mirror.lock().unwrap().clone(),
        "tables": tables,
    });
    let _ = state::atomic_write(&sh.cfg.publisher.state_dir.join("status.json"), v.to_string().as_bytes());
}

fn run(cfg: Config, once: bool) -> Result<i32> {
    let _local = lock::LocalLock::acquire(&cfg.publisher.state_dir)?;
    let (_, lake) = lake(&cfg)?;
    let resource = format!("cdc-publisher/{}", &sha256_hex(lake.landing.as_bytes())[..16]);
    let mut mirror_watch = mirror::MirrorWatch::new(&cfg, &lake.item_root)?;
    let sh = Arc::new(Shared {
        cfg: cfg.clone(),
        lake,
        stop: AtomicBool::new(false),
        lock_ok: AtomicBool::new(false),
        partner_done: AtomicBool::new(false),
        status: Mutex::new(BTreeMap::new()),
        capture: Mutex::new(serde_json::Value::Null),
        mirror: Mutex::new(serde_json::Value::Null),
    });
    {
        let s = sh.clone();
        ctrlc::set_handler(move || s.stop.store(true, Ordering::SeqCst)).context("cannot install signal handler")?;
    }
    info!("publisher.start", "version": VERSION, "pid": std::process::id(), "once": once,
          "tables": cfg.publisher.tables, "window_ms": cfg.publisher.batch_window_ms);
    let tables = loop {
        match discover(&cfg) {
            Ok(t) => break t,
            Err(e) => {
                warn!("sql.unavailable", "error": log::chain(&e));
                if once {
                    return Err(e);
                }
                worker::sleep_unless_stopped(&sh, Duration::from_secs(5));
                if sh.stop.load(Ordering::SeqCst) {
                    return Ok(0);
                }
            }
        }
    };
    if tables.is_empty() {
        bail!("no CDC-enabled table matches publisher.tables");
    }
    let mut keeper = LockKeeper { resource, conn: None, last: String::new() };
    keeper.maintain(&cfg, &sh);
    if once && !sh.lock_ok.load(Ordering::SeqCst) {
        bail!("another publisher holds the SQL application lock");
    }
    let handles: Vec<_> = tables
        .into_iter()
        .map(|(s, t)| {
            let sh = sh.clone();
            std::thread::Builder::new()
                .name(format!("{s}.{t}"))
                .spawn(move || worker::run_table(sh, s, t, once))
                .expect("spawn worker")
        })
        .collect();
    let mut last_lock = Instant::now();
    let mut last_status = Instant::now() - Duration::from_secs(10);
    let mut watch = capture::CaptureWatch::new(cfg.publisher.capture_alert_s);
    let mut last_capture = Instant::now() - Duration::from_secs(60);
    let mirror_every = Duration::from_secs(cfg.publisher.mirror_watch_s.max(1));
    let mut last_mirror = Instant::now();
    while !handles.iter().all(|h| h.is_finished()) {
        if last_lock.elapsed() >= Duration::from_secs(5) {
            keeper.maintain(&cfg, &sh);
            last_lock = Instant::now();
        }
        if last_capture.elapsed() >= Duration::from_secs(30) {
            if let Some(c) = keeper.conn.as_ref() {
                *sh.capture.lock().unwrap() = watch.check(c);
            }
            last_capture = Instant::now();
        }
        if let Some(w) = mirror_watch.as_mut() {
            if last_mirror.elapsed() >= mirror_every {
                let published = sh.status.lock().unwrap().clone();
                *sh.mirror.lock().unwrap() = w.check(sh.lock_ok.load(Ordering::SeqCst), &published);
                last_mirror = Instant::now();
            }
        }
        if last_status.elapsed() >= Duration::from_secs(5) {
            write_status(&sh);
            last_status = Instant::now();
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    let healthy: Vec<bool> = handles.into_iter().map(|h| h.join().unwrap_or(false)).collect();
    write_status(&sh);
    info!("publisher.stop", "stopped_tables": healthy.iter().filter(|h| !**h).count());
    Ok(if healthy.iter().all(|h| *h) { 0 } else { 3 })
}
