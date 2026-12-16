use anyhow::{bail, Context, Result};
use serde::Deserialize;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub source: Source,
    pub target: Target,
    #[serde(default)]
    pub publisher: Publisher,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Source {
    pub server: String,
    pub database: String,
    #[serde(default = "default_driver")]
    pub driver: String,
    #[serde(default = "default_auth")]
    pub authentication: String,
    #[serde(default)]
    pub user: Option<String>,
    #[serde(default = "yes")]
    pub encrypt: bool,
    #[serde(default)]
    pub trust_server_certificate: bool,
    #[serde(default = "yes")]
    pub multi_subnet_failover: bool,
    #[serde(default = "default_login_timeout")]
    pub login_timeout_s: u32,
    #[serde(default = "default_query_timeout")]
    pub query_timeout_s: usize,
    /// Full ODBC connection string; overrides every other connection field when set.
    #[serde(default)]
    pub connection_string: Option<String>,
    /// ReadOnly routes an AG listener connection to a readable secondary through the read-only routing list.
    #[serde(default = "default_intent")]
    pub application_intent: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Target {
    #[serde(default)]
    pub landing_zone: String,
    #[serde(default = "default_target_auth")]
    pub auth: String,
    #[serde(default)]
    pub client_id: Option<String>,
    #[serde(default = "default_partner")]
    pub partner_name: String,
    #[serde(default = "default_http_timeout")]
    pub http_timeout_s: u64,
    #[serde(default = "default_fabric_api")]
    pub fabric_api: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Publisher {
    #[serde(default = "default_state_dir")]
    pub state_dir: PathBuf,
    #[serde(default)]
    pub log_file: Option<PathBuf>,
    #[serde(default = "default_tables")]
    pub tables: Vec<String>,
    #[serde(default = "default_window")]
    pub batch_window_ms: u64,
    #[serde(default = "default_max_rows")]
    pub max_rows_per_file: usize,
    #[serde(default = "default_snapshot_rows")]
    pub snapshot_chunk_rows: usize,
    #[serde(default = "default_insert_marker")]
    pub insert_marker: String,
    #[serde(default = "default_text")]
    pub max_text_bytes: usize,
    #[serde(default = "default_fetch")]
    pub fetch_rows: usize,
    #[serde(default = "default_on_ddl")]
    pub on_ddl: String,
    #[serde(default = "default_reconcile_margin")]
    pub reconcile_margin_s: i64,
    #[serde(default = "default_max_backoff")]
    pub max_backoff_s: u64,
    #[serde(default = "default_capture_alert")]
    pub capture_alert_s: u64,
    #[serde(default = "default_mirror_watch")]
    pub mirror_watch_s: u64,
    #[serde(default = "yes")]
    pub mirror_auto_start: bool,
    #[serde(default = "default_mirror_stale")]
    pub mirror_stale_alert_s: u64,
    #[serde(default = "default_endpoint_refresh")]
    pub endpoint_refresh_s: u64,
}

impl Default for Publisher {
    fn default() -> Self {
        toml::from_str("").expect("defaults")
    }
}

fn yes() -> bool { true }
fn default_driver() -> String { "ODBC Driver 18 for SQL Server".into() }
fn default_auth() -> String { "windows".into() }
fn default_intent() -> String { "ReadWrite".into() }
fn default_login_timeout() -> u32 { 15 }
fn default_query_timeout() -> usize { 120 }
fn default_target_auth() -> String { "msi".into() }
fn default_partner() -> String { "cdc-publisher-lab".into() }
fn default_http_timeout() -> u64 { 120 }
fn default_state_dir() -> PathBuf { PathBuf::from("state") }
fn default_tables() -> Vec<String> { vec!["*".into()] }
fn default_window() -> u64 { 2000 }
fn default_max_rows() -> usize { 100_000 }
fn default_snapshot_rows() -> usize { 500_000 }
fn default_insert_marker() -> String { "auto".into() }
fn default_text() -> usize { 65_536 }
fn default_fetch() -> usize { 10_000 }
fn default_on_ddl() -> String { "stop".into() }
fn default_reconcile_margin() -> i64 { 5 }
fn default_max_backoff() -> u64 { 30 }
fn default_capture_alert() -> u64 { 120 }
fn default_fabric_api() -> String { "https://api.fabric.microsoft.com/v1".into() }
fn default_mirror_watch() -> u64 { 60 }
fn default_mirror_stale() -> u64 { 600 }
fn default_endpoint_refresh() -> u64 { 60 }

impl Config {
    pub fn load(path: &Path) -> Result<Config> {
        let text = std::fs::read_to_string(path)
            .with_context(|| format!("cannot read config {}", path.display()))?;
        let mut cfg: Config = toml::from_str(&text).context("invalid config TOML")?;
        if let Ok(v) = std::env::var("PUBLISHER_LANDING_ZONE") {
            if !v.trim().is_empty() {
                cfg.target.landing_zone = v.trim().to_string();
            }
        }
        if cfg.publisher.state_dir.is_relative() {
            let base = path.parent().unwrap_or(Path::new("."));
            cfg.publisher.state_dir = base.join(&cfg.publisher.state_dir);
        }
        if let Some(log) = &cfg.publisher.log_file {
            if log.is_relative() {
                let base = path.parent().unwrap_or(Path::new("."));
                cfg.publisher.log_file = Some(base.join(log));
            }
        }
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<()> {
        let p = &self.publisher;
        if !matches!(self.source.authentication.as_str(), "windows" | "sql") {
            bail!("source.authentication must be windows or sql");
        }
        if self.source.authentication == "sql" && self.source.user.is_none() {
            bail!("source.user is required for SQL authentication");
        }
        if !matches!(self.target.auth.as_str(), "msi" | "arc" | "cli" | "env") {
            bail!("target.auth must be msi, arc, cli or env");
        }
        if !matches!(self.source.application_intent.as_str(), "ReadWrite" | "ReadOnly") {
            bail!("source.application_intent must be ReadWrite or ReadOnly");
        }
        if !matches!(p.insert_marker.as_str(), "auto" | "upsert") {
            bail!("publisher.insert_marker must be auto or upsert");
        }
        if !matches!(p.on_ddl.as_str(), "stop" | "continue") {
            bail!("publisher.on_ddl must be stop or continue");
        }
        if p.max_rows_per_file == 0 || p.snapshot_chunk_rows == 0 || p.fetch_rows == 0 {
            bail!("row limits must be positive");
        }
        if p.max_backoff_s == 0 {
            bail!("publisher.max_backoff_s must be positive");
        }
        if p.mirror_watch_s > 0 && !self.target.fabric_api.starts_with("https://") {
            bail!("target.fabric_api must start with https://");
        }
        if p.tables.is_empty() {
            bail!("publisher.tables must list tables or contain \"*\"");
        }
        Ok(())
    }

    pub fn connection_string(&self) -> Result<String> {
        let s = &self.source;
        if let Some(cs) = &s.connection_string {
            return Ok(cs.clone());
        }
        let yn = |b: bool| if b { "Yes" } else { "No" };
        let mut cs = format!(
            "Driver={{{}}};Server={};Database={};Encrypt={};TrustServerCertificate={};MultiSubnetFailover={};ApplicationIntent={};APP=cdc-publisher;",
            s.driver, s.server, s.database, yn(s.encrypt), yn(s.trust_server_certificate), yn(s.multi_subnet_failover), s.application_intent
        );
        if s.authentication == "windows" {
            cs.push_str("Trusted_Connection=Yes;");
        } else {
            let pwd = std::env::var("PUBLISHER_SQL_PASSWORD")
                .context("PUBLISHER_SQL_PASSWORD is required for SQL authentication")?;
            cs.push_str(&format!("UID={};PWD={{{}}};", s.user.as_deref().unwrap_or(""), pwd.replace('}', "}}")));
        }
        Ok(cs)
    }

    /// Returns true when `schema.table` is selected by `publisher.tables`.
    pub fn selects(&self, schema: &str, table: &str) -> bool {
        let full = format!("{schema}.{table}").to_lowercase();
        self.publisher.tables.iter().any(|t| t == "*" || t.to_lowercase() == full)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_and_selection() {
        let cfg: Config = toml::from_str(
            "[source]\nserver='s'\ndatabase='d'\n[target]\nlanding_zone='x'\n[publisher]\ntables=['dbo.Orders']\n",
        )
        .unwrap();
        cfg.validate().unwrap();
        assert_eq!(cfg.publisher.batch_window_ms, 2000);
        assert!(cfg.selects("dbo", "orders"));
        assert!(!cfg.selects("dbo", "LoadEvents"));
        assert!(cfg.connection_string().unwrap().contains("MultiSubnetFailover=Yes"));
        assert!(cfg.connection_string().unwrap().contains("ApplicationIntent=ReadWrite"));
    }

    #[test]
    fn example_config_parses() {
        let cfg: Config = toml::from_str(include_str!("../publisher.toml.example")).unwrap();
        cfg.validate().unwrap();
    }
}
