use crate::auth::TokenSource;
use crate::output::fatal;
use anyhow::{anyhow, bail, Context, Result};
use base64::Engine;
use reqwest::blocking::{Client, Response};
use reqwest::Method;
use sha2::{Digest, Sha256};
use std::sync::Arc;

const API_VERSION: &str = "2023-08-03";
const CHUNK: usize = 32 << 20;

pub struct OneLake {
    http: Client,
    auth: Arc<TokenSource>,
    host: String,
    /// `/<workspace>/<item>`
    pub item_root: String,
    /// `/<workspace>/<item>/Files/LandingZone`
    pub landing: String,
}

pub struct Head {
    pub len: u64,
    pub etag: String,
    pub props: Vec<(String, String)>,
    pub is_dir: bool,
}

pub enum Published {
    Created,
    AlreadyPresent,
}

pub fn sha256_hex(b: &[u8]) -> String {
    Sha256::digest(b).iter().map(|x| format!("{x:02x}")).collect()
}

/// Percent-encodes a path, keeping `/` and RFC 3986 unreserved characters.
pub fn enc_path(p: &str) -> String {
    let mut s = String::with_capacity(p.len());
    for b in p.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
            s.push(b as char);
        } else {
            s.push_str(&format!("%{b:02X}"));
        }
    }
    s
}

/// Splits a landing-zone URL into host, item root and landing-zone path.
pub fn parse_landing_zone(url: &str) -> Result<(String, String, String)> {
    let rest = url.trim().strip_prefix("https://").context("landing_zone must start with https://")?;
    let (host, path) = rest.split_once('/').context("landing_zone has no path")?;
    if !host.ends_with("onelake.dfs.fabric.microsoft.com") {
        bail!("landing_zone host must be a OneLake DFS endpoint");
    }
    if path.contains('?') || path.contains('#') {
        bail!("landing_zone must not contain a query or fragment");
    }
    let path = format!("/{}", path.trim_matches('/'));
    let item_root = path
        .strip_suffix("/Files/LandingZone")
        .context("landing_zone must end with /Files/LandingZone")?
        .to_string();
    if item_root.matches('/').count() != 2 {
        bail!("landing_zone must be /<workspace>/<item>/Files/LandingZone");
    }
    Ok((host.to_string(), item_root, path))
}

fn encode_props(props: &[(&str, &str)]) -> String {
    props
        .iter()
        .map(|(k, v)| format!("{k}={}", base64::engine::general_purpose::STANDARD.encode(v)))
        .collect::<Vec<_>>()
        .join(",")
}

fn decode_props(h: &str) -> Vec<(String, String)> {
    h.split(',')
        .filter_map(|kv| {
            let (k, v) = kv.split_once('=')?;
            let v = base64::engine::general_purpose::STANDARD.decode(v.trim()).ok()?;
            Some((k.trim().to_string(), String::from_utf8(v).ok()?))
        })
        .collect()
}

impl OneLake {
    pub fn new(landing_zone: &str, auth: Arc<TokenSource>, timeout_s: u64) -> Result<OneLake> {
        let (host, item_root, landing) = parse_landing_zone(landing_zone)?;
        let http = Client::builder().timeout(std::time::Duration::from_secs(timeout_s)).build()?;
        Ok(OneLake { http, auth, host, item_root, landing })
    }

    pub fn table_dir(&self, schema: &str, table: &str) -> String {
        format!("{}/{schema}.schema/{table}", self.landing)
    }

    fn send(&self, method: Method, path: &str, query: &str, headers: &[(&str, String)], body: Vec<u8>) -> Result<Response> {
        let url = format!("https://{}{}{}", self.host, enc_path(path), query);
        let token = self.auth.token()?;
        let date = chrono::Utc::now().format("%a, %d %b %Y %H:%M:%S GMT").to_string();
        let mut rq = self
            .http
            .request(method.clone(), &url)
            .bearer_auth(token)
            .header("x-ms-version", API_VERSION)
            .header("x-ms-date", date);
        for (k, v) in headers {
            rq = rq.header(*k, v);
        }
        if method != Method::HEAD && method != Method::GET && method != Method::DELETE {
            rq = rq.body(body);
        }
        let r = rq.send().with_context(|| format!("OneLake {method} {path}: transport error"))?;
        if r.status().as_u16() == 401 {
            self.auth.invalidate();
        }
        Ok(r)
    }

    fn fail(method: &str, path: &str, r: Response) -> anyhow::Error {
        let status = r.status().as_u16();
        let code = r
            .headers()
            .get("x-ms-error-code")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        let body: String = r.text().unwrap_or_default().chars().take(300).collect();
        anyhow!("OneLake {method} {path} failed: HTTP {status} {code} {body}")
    }

    pub fn head(&self, path: &str) -> Result<Option<Head>> {
        let r = self.send(Method::HEAD, path, "", &[], Vec::new())?;
        match r.status().as_u16() {
            200 => {
                let h = r.headers();
                let get = |n: &str| h.get(n).and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
                Ok(Some(Head {
                    len: get("content-length").parse().unwrap_or(0),
                    etag: get("etag"),
                    props: decode_props(&get("x-ms-properties")),
                    is_dir: get("x-ms-resource-type") == "directory",
                }))
            }
            404 => Ok(None),
            _ => Err(Self::fail("HEAD", path, r)),
        }
    }

    pub fn get(&self, path: &str) -> Result<Option<Vec<u8>>> {
        let r = self.send(Method::GET, path, "", &[], Vec::new())?;
        match r.status().as_u16() {
            200 => Ok(Some(r.bytes()?.to_vec())),
            404 => Ok(None),
            _ => Err(Self::fail("GET", path, r)),
        }
    }

    pub fn ensure_dir(&self, path: &str) -> Result<()> {
        let r = self.send(Method::PUT, path, "?resource=directory", &[("If-None-Match", "*".into())], Vec::new())?;
        match r.status().as_u16() {
            201 | 409 => {}
            _ => return Err(Self::fail("PUT directory", path, r)),
        }
        match self.head(path)? {
            Some(h) if h.is_dir => Ok(()),
            Some(_) => Err(fatal(format!("{path} exists and is not a directory"))),
            None => bail!("{path} was not created"),
        }
    }

    pub fn delete_dir(&self, path: &str) -> Result<()> {
        let mut continuation: Option<String> = None;
        loop {
            let q = match &continuation {
                Some(c) => format!("?recursive=true&continuation={}", enc_path(c).replace('/', "%2F")),
                None => "?recursive=true".to_string(),
            };
            let r = self.send(Method::DELETE, path, &q, &[], Vec::new())?;
            match r.status().as_u16() {
                200 | 202 => {
                    continuation = r
                        .headers()
                        .get("x-ms-continuation")
                        .and_then(|v| v.to_str().ok())
                        .map(|s| s.to_string())
                        .filter(|s| !s.is_empty());
                    if continuation.is_none() {
                        return Ok(());
                    }
                }
                404 => return Ok(()),
                _ => return Err(Self::fail("DELETE", path, r)),
            }
        }
    }

    /// Creates a file and writes its content in one or more appends, then flushes and closes it.
    fn write_file(&self, path: &str, content: &[u8], props: &str) -> Result<()> {
        let ph: Vec<(&str, String)> =
            if props.is_empty() { Vec::new() } else { vec![("x-ms-properties", props.to_string())] };
        let r = self.send(Method::PUT, path, "?resource=file", &ph, Vec::new())?;
        if r.status().as_u16() != 201 {
            return Err(Self::fail("PUT file", path, r));
        }
        let mut pos = 0usize;
        for chunk in content.chunks(CHUNK) {
            let r = self.send(
                Method::PATCH,
                path,
                &format!("?action=append&position={pos}"),
                &[("Content-Type", "application/octet-stream".into())],
                chunk.to_vec(),
            )?;
            if r.status().as_u16() != 202 {
                return Err(Self::fail("PATCH append", path, r));
            }
            pos += chunk.len();
        }
        // Properties are set at create time; OneLake rejects x-ms-properties on flush (UnsupportedHeader).
        let r = self.send(Method::PATCH, path, &format!("?action=flush&position={pos}&close=true"), &[], Vec::new())?;
        if r.status().as_u16() != 200 {
            return Err(Self::fail("PATCH flush", path, r));
        }
        Ok(())
    }

    /// Compares an existing file with the expected bytes. Content conflicts are fatal.
    fn verify(&self, path: &str, h: &Head, content: &[u8], sha: &str) -> Result<()> {
        if h.len != content.len() as u64 {
            return Err(fatal(format!(
                "{path} already exists with {} bytes, expected {}; refusing to overwrite",
                h.len,
                content.len()
            )));
        }
        if let Some((_, v)) = h.props.iter().find(|(k, _)| k == "sha256") {
            if v == sha {
                return Ok(());
            }
            return Err(fatal(format!("{path} already exists with different content (sha256 {v})")));
        }
        let got = self.get(path)?.with_context(|| format!("{path} disappeared during verification"))?;
        if sha256_hex(&got) != sha {
            return Err(fatal(format!("{path} already exists with different content")));
        }
        Ok(())
    }

    /// Publishes an immutable file: write under an underscore name, then rename to the final name
    /// with If-None-Match so an existing final file is never replaced.
    pub fn publish(&self, dir: &str, name: &str, content: &[u8], label: &str) -> Result<Published> {
        let sha = sha256_hex(content);
        let final_path = format!("{dir}/{name}");
        if let Some(h) = self.head(&final_path)? {
            self.verify(&final_path, &h, content, &sha)?;
            return Ok(Published::AlreadyPresent);
        }
        let stage = format!("{dir}/_stage_{name}");
        self.write_file(&stage, content, &encode_props(&[("sha256", &sha)]))?;
        crate::fault::hit("after_stage", label);
        let sh = self.head(&stage)?.with_context(|| format!("{stage} missing after flush"))?;
        if sh.len != content.len() as u64 {
            bail!("{stage} has {} bytes after flush, expected {}", sh.len, content.len());
        }
        let r = self.send(
            Method::PUT,
            &final_path,
            "",
            &[
                ("x-ms-rename-source", enc_path(&stage)),
                ("If-None-Match", "*".into()),
                ("x-ms-source-if-match", sh.etag.clone()),
            ],
            Vec::new(),
        )?;
        let status = r.status().as_u16();
        if !matches!(status, 201 | 404 | 409 | 412) {
            return Err(Self::fail("PUT rename", &final_path, r));
        }
        crate::fault::hit("after_rename", label);
        let h = self
            .head(&final_path)?
            .with_context(|| format!("rename of {stage} returned HTTP {status} but {final_path} is missing"))?;
        self.verify(&final_path, &h, content, &sha)?;
        Ok(if status == 201 { Published::Created } else { Published::AlreadyPresent })
    }

    /// Writes a small control file once. An existing file with other content is fatal.
    pub fn put_once(&self, path: &str, content: &[u8], must_match: bool) -> Result<()> {
        if let Some(existing) = self.get(path)? {
            if must_match && existing != content {
                return Err(fatal(format!(
                    "{path} exists with different content: {}",
                    String::from_utf8_lossy(&existing)
                )));
            }
            return Ok(());
        }
        self.write_file(path, content, "")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_landing_zone() {
        let (h, item, lz) =
            parse_landing_zone("https://onelake.dfs.fabric.microsoft.com/ws-id/item-id/Files/LandingZone/").unwrap();
        assert_eq!(h, "onelake.dfs.fabric.microsoft.com");
        assert_eq!(item, "/ws-id/item-id");
        assert_eq!(lz, "/ws-id/item-id/Files/LandingZone");
        assert!(parse_landing_zone("https://example.com/a/b/Files/LandingZone").is_err());
        assert!(parse_landing_zone("https://onelake.dfs.fabric.microsoft.com/a/Files/LandingZone").is_err());
    }

    #[test]
    fn encodes_paths_and_properties() {
        assert_eq!(enc_path("/ws/My Item/dbo.schema/T#1"), "/ws/My%20Item/dbo.schema/T%231");
        let p = encode_props(&[("sha256", "abc")]);
        assert_eq!(decode_props(&p), vec![("sha256".to_string(), "abc".to_string())]);
        assert_eq!(sha256_hex(b"").len(), 64);
    }
}
