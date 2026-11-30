use anyhow::{bail, Context, Result};
use base64::Engine;
use std::sync::Mutex;

pub struct TokenSource {
    mode: String,
    client_id: Option<String>,
    resource: &'static str,
    http: reqwest::blocking::Client,
    cache: Mutex<Option<(String, i64)>>,
}

/// Audience of OneLake (DFS) tokens.
pub const STORAGE: &str = "https://storage.azure.com/";
/// Audience of Fabric REST API tokens.
pub const FABRIC: &str = "https://api.fabric.microsoft.com/";

impl TokenSource {
    pub fn new(mode: &str, client_id: Option<String>, resource: &'static str) -> Result<TokenSource> {
        let http = reqwest::blocking::Client::builder()
            .no_proxy()
            .timeout(std::time::Duration::from_secs(30))
            .build()?;
        Ok(TokenSource { mode: mode.to_string(), client_id, resource, http, cache: Mutex::new(None) })
    }

    /// Returns a cached token for the configured audience, refreshing it five minutes before expiry.
    pub fn token(&self) -> Result<String> {
        let now = chrono::Utc::now().timestamp();
        if let Some((t, exp)) = self.cache.lock().unwrap().as_ref() {
            if *exp - 300 > now {
                return Ok(t.clone());
            }
        }
        let t = self.fetch()?;
        let exp = jwt_exp(&t).unwrap_or(now + 600);
        *self.cache.lock().unwrap() = Some((t.clone(), exp));
        Ok(t)
    }

    pub fn invalidate(&self) {
        *self.cache.lock().unwrap() = None;
    }

    pub fn expiry(&self) -> Option<i64> {
        self.cache.lock().unwrap().as_ref().map(|c| c.1)
    }

    fn fetch(&self) -> Result<String> {
        let t = match self.mode.as_str() {
            "msi" => {
                let mut url = format!(
                    "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource={}",
                    crate::onelake::enc_path(self.resource).replace('/', "%2F")
                );
                if let Some(c) = &self.client_id {
                    url.push_str(&format!("&client_id={c}"));
                }
                let r = self.http.get(url).header("Metadata", "true").send().context("IMDS request failed")?;
                let status = r.status().as_u16();
                let body: serde_json::Value = serde_json::from_str(&r.text()?).context("IMDS returned invalid JSON")?;
                if status != 200 {
                    bail!("IMDS token request failed (HTTP {status}): {}", body.get("error_description").unwrap_or(&body));
                }
                body["access_token"].as_str().context("IMDS response has no access_token")?.to_string()
            }
            "cli" => {
                let args = ["account", "get-access-token", "--resource", self.resource, "--query", "accessToken", "-o", "tsv"];
                let out = if cfg!(windows) {
                    std::process::Command::new("cmd").arg("/C").arg("az").args(args).output()
                } else {
                    std::process::Command::new("az").args(args).output()
                }
                .context("cannot run az")?;
                if !out.status.success() {
                    bail!("az get-access-token failed: {}", String::from_utf8_lossy(&out.stderr).trim());
                }
                String::from_utf8(out.stdout)?.trim().to_string()
            }
            _ => {
                let var = if self.resource == FABRIC { "FABRIC_ACCESS_TOKEN" } else { "ONELAKE_ACCESS_TOKEN" };
                std::env::var(var).with_context(|| format!("{var} is not set"))?.trim().to_string()
            }
        };
        if t.is_empty() {
            bail!("empty access token");
        }
        Ok(t)
    }
}

/// Reads the `exp` claim of a JWT without validating it.
pub fn jwt_exp(token: &str) -> Option<i64> {
    let payload = token.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload.trim_end_matches('=')).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    v.get("exp")?.as_i64()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_jwt_expiry() {
        let enc = |s: &str| base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(s);
        let t = format!("{}.{}.sig", enc("{\"alg\":\"none\"}"), enc("{\"exp\":1700000000,\"aud\":\"x\"}"));
        assert_eq!(jwt_exp(&t), Some(1_700_000_000));
        assert_eq!(jwt_exp("not-a-jwt"), None);
    }
}
