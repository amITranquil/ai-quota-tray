//! Quota sources. Each provider is read-only: credentials are read from the
//! files (or macOS Keychain) the official tools maintain, and sent only to the
//! vendor that issued them. Nothing is ever written back.
//!
//! See docs/providers.md for the endpoints and response shapes.

use serde::Serialize;
use serde_json::Value;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const CLAUDE_URL: &str = "https://api.anthropic.com/api/oauth/usage";
const CODEX_URL: &str = "https://chatgpt.com/backend-api/wham/usage";
const HTTP_TIMEOUT: Duration = Duration::from_secs(20);
const AGY_TIMEOUT: Duration = Duration::from_secs(45);
/// Minimum / default wait after a 429, in seconds. The usage endpoints are touchy.
const MIN_BACKOFF: u64 = 300;
const DEFAULT_BACKOFF: u64 = 600;

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Limit {
    pub group: Option<String>,
    pub label: String,
    /// Remaining percentage, 0..=100.
    pub remaining: f64,
    /// Unix epoch milliseconds, if known.
    pub resets_at: Option<i64>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Provider {
    pub key: String,
    pub name: String,
    pub plan: Option<String>,
    /// Shown instead of the limits when there is no data at all.
    pub error: Option<String>,
    /// Shown above (stale) limits, e.g. "rate limited, showing data from 18:20".
    pub note: Option<String>,
    pub limits: Vec<Limit>,
    /// When these limits were fetched (epoch ms).
    pub as_of: i64,
    /// Seconds to wait before asking this provider again (set on HTTP 429).
    #[serde(skip)]
    pub retry_after: Option<u64>,
}

impl Provider {
    fn new(key: &str, name: &str) -> Self {
        Provider {
            key: key.into(),
            name: name.into(),
            plan: None,
            error: None,
            note: None,
            limits: Vec::new(),
            as_of: now_ms(),
            retry_after: None,
        }
    }

    fn fail(&mut self, err: HttpError, expired_msg: &str) {
        match err {
            HttpError::RateLimited(secs) => {
                self.error = Some("Rate limited by the server".into());
                self.retry_after = Some(secs);
            }
            HttpError::Unauthorized => self.error = Some(expired_msg.into()),
            HttpError::Other(msg) => self.error = Some(msg),
        }
    }
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Display order in the popup.
pub fn rank(key: &str) -> u8 {
    match key {
        "claude" => 0,
        "codex" => 1,
        _ => 2,
    }
}

/// Fetch every installed provider in parallel, except the ones in `skip`
/// (those are backing off after a 429).
pub fn fetch_all(skip: &[String]) -> Vec<Provider> {
    let wanted = |k: &str| !skip.iter().any(|s| s == k);
    std::thread::scope(|scope| {
        let jobs = [
            wanted("claude").then(|| scope.spawn(claude)),
            wanted("codex").then(|| scope.spawn(codex)),
            wanted("agy").then(|| scope.spawn(agy)),
        ];
        jobs.into_iter()
            .flatten()
            .filter_map(|job| job.join().ok().flatten())
            .collect()
    })
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

fn home() -> PathBuf {
    let var = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    std::env::var_os(var).map(PathBuf::from).unwrap_or_default()
}

fn dir_from_env(var: &str, default_name: &str) -> PathBuf {
    match std::env::var_os(var) {
        Some(v) if !v.is_empty() => PathBuf::from(v),
        _ => home().join(default_name),
    }
}

fn parse_time(v: &Value) -> Option<i64> {
    let s = v.as_str()?;
    chrono::DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|t| t.timestamp_millis())
}

fn window_label(seconds: f64) -> String {
    let s = seconds.round() as i64;
    match s {
        18_000 => "5-hour".into(),
        604_800 => "Weekly".into(),
        _ if s >= 86_400 && s % 86_400 == 0 => format!("{}-day", s / 86_400),
        _ => format!("{}-hour", (seconds / 3600.0).round() as i64),
    }
}

fn limit(group: Option<String>, label: impl Into<String>, remaining: f64, resets_at: Option<i64>) -> Limit {
    Limit {
        group,
        label: label.into(),
        remaining: remaining.clamp(0.0, 100.0),
        resets_at,
    }
}

enum HttpError {
    RateLimited(u64),
    Unauthorized,
    Other(String),
}

fn get_json(url: &str, headers: &[(&str, &str)]) -> Result<Value, HttpError> {
    let agent = ureq::AgentBuilder::new().timeout(HTTP_TIMEOUT).build();
    let mut req = agent.get(url);
    for (k, v) in headers {
        req = req.set(k, v);
    }
    match req.call() {
        Ok(resp) => {
            let body = resp.into_string().map_err(|e| HttpError::Other(e.to_string()))?;
            serde_json::from_str(&body).map_err(|e| HttpError::Other(format!("Unexpected response: {e}")))
        }
        Err(ureq::Error::Status(429, resp)) => {
            let secs = resp
                .header("retry-after")
                .and_then(|v| v.trim().parse::<u64>().ok())
                .map(|s| s.max(MIN_BACKOFF))
                .unwrap_or(DEFAULT_BACKOFF);
            Err(HttpError::RateLimited(secs))
        }
        Err(ureq::Error::Status(401 | 403, _)) => Err(HttpError::Unauthorized),
        Err(ureq::Error::Status(code, _)) => Err(HttpError::Other(format!("HTTP {code}"))),
        Err(e) => Err(HttpError::Other(e.to_string())),
    }
}

// ---------------------------------------------------------------------------
// Claude Code
// ---------------------------------------------------------------------------

fn claude_credentials() -> Option<String> {
    let dir = dir_from_env("CLAUDE_CONFIG_DIR", ".claude");
    if let Ok(raw) = std::fs::read_to_string(dir.join(".credentials.json")) {
        return Some(raw);
    }
    // On macOS Claude Code keeps the token in the login Keychain.
    #[cfg(target_os = "macos")]
    if dir.exists() {
        let out = Command::new("/usr/bin/security")
            .args(["find-generic-password", "-s", "Claude Code-credentials", "-w"])
            .stderr(Stdio::null())
            .output()
            .ok()?;
        if out.status.success() {
            return Some(String::from_utf8_lossy(&out.stdout).trim().to_string());
        }
    }
    None
}

fn claude() -> Option<Provider> {
    let raw = claude_credentials()?; // not installed -> not shown
    let mut p = Provider::new("claude", "Claude Code");
    let expired = "Login expired - open Claude Code once to refresh it";

    let v: Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(_) => {
            p.error = Some("Could not read Claude Code credentials".into());
            return Some(p);
        }
    };
    let o = &v["claudeAiOauth"];
    let Some(token) = o["accessToken"].as_str() else {
        p.error = Some("Not logged in to a Claude subscription".into());
        return Some(p);
    };
    p.plan = o["subscriptionType"].as_str().map(String::from);
    if matches!(o["expiresAt"].as_i64(), Some(exp) if exp < now_ms()) {
        p.error = Some(expired.into());
        return Some(p);
    }

    let auth = format!("Bearer {token}");
    match get_json(CLAUDE_URL, &[("Authorization", &auth), ("anthropic-beta", "oauth-2025-04-20")]) {
        Ok(u) => {
            for (key, label) in [
                ("five_hour", "5-hour"),
                ("seven_day", "Weekly"),
                ("seven_day_opus", "Weekly (Opus)"),
                ("seven_day_sonnet", "Weekly (Sonnet)"),
            ] {
                let w = &u[key];
                if let Some(used) = w["utilization_precise"].as_f64().or(w["utilization"].as_f64()) {
                    p.limits.push(limit(None, label, 100.0 - used, parse_time(&w["resets_at"])));
                }
            }
        }
        Err(e) => p.fail(e, expired),
    }
    Some(p)
}

// ---------------------------------------------------------------------------
// OpenAI Codex
// ---------------------------------------------------------------------------

fn codex_limits(group: Option<String>, rl: &Value, out: &mut Vec<Limit>) {
    for w in [&rl["primary_window"], &rl["secondary_window"]] {
        let Some(used) = w["used_percent"].as_f64() else { continue };
        let resets_at = w["reset_at"]
            .as_i64()
            .map(|s| s * 1000)
            .or_else(|| w["reset_after_seconds"].as_f64().map(|s| now_ms() + (s * 1000.0) as i64));
        let label = w["limit_window_seconds"].as_f64().map(window_label).unwrap_or_else(|| "Limit".into());
        out.push(limit(group.clone(), label, 100.0 - used, resets_at));
    }
}

fn codex() -> Option<Provider> {
    let raw = std::fs::read_to_string(dir_from_env("CODEX_HOME", ".codex").join("auth.json")).ok()?;
    let mut p = Provider::new("codex", "Codex");
    let expired = "Login expired - open Codex once to refresh it";

    let v: Value = serde_json::from_str(&raw).unwrap_or(Value::Null);
    let t = &v["tokens"];
    let Some(token) = t["access_token"].as_str() else {
        p.error = Some("Not signed in with ChatGPT (API-key mode has no plan quota)".into());
        return Some(p);
    };

    let auth = format!("Bearer {token}");
    let mut headers = vec![("Authorization", auth.as_str()), ("User-Agent", "codex-cli")];
    if let Some(account) = t["account_id"].as_str() {
        headers.push(("ChatGPT-Account-Id", account));
    }
    match get_json(CODEX_URL, &headers) {
        Ok(u) => {
            p.plan = u["plan_type"].as_str().map(String::from);
            codex_limits(None, &u["rate_limit"], &mut p.limits);
            if let Some(extra) = u["additional_rate_limits"].as_array() {
                for x in extra {
                    let name = x["limit_name"].as_str().map(String::from);
                    codex_limits(name, &x["rate_limit"], &mut p.limits);
                }
            }
        }
        Err(e) => p.fail(e, expired),
    }
    Some(p)
}

// ---------------------------------------------------------------------------
// Google Antigravity (agy)
// ---------------------------------------------------------------------------

fn find_agy() -> Option<PathBuf> {
    let names: &[&str] = if cfg!(windows) { &["agy.exe", "agy.cmd", "agy.bat"] } else { &["agy"] };
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            for n in names {
                let c = dir.join(n);
                if c.is_file() {
                    return Some(c);
                }
            }
        }
    }
    let mut extra: Vec<PathBuf> = Vec::new();
    if cfg!(windows) {
        if let Some(local) = std::env::var_os("LOCALAPPDATA") {
            extra.push(PathBuf::from(local).join("agy").join("bin").join("agy.exe"));
        }
    } else {
        extra.push(home().join(".local/bin/agy"));
        extra.push(PathBuf::from("/opt/homebrew/bin/agy"));
        extra.push(PathBuf::from("/usr/local/bin/agy"));
    }
    if let Some(found) = extra.into_iter().find(|c| c.is_file()) {
        return Some(found);
    }
    // GUI apps on macOS get a minimal PATH; ask the user's login shell.
    #[cfg(target_os = "macos")]
    {
        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
        if let Ok(out) = Command::new(shell).args(["-lc", "command -v agy"]).output() {
            let p = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

fn agy_command(exe: &PathBuf) -> Command {
    let is_script = exe
        .extension()
        .map(|e| e.eq_ignore_ascii_case("cmd") || e.eq_ignore_ascii_case("bat"))
        .unwrap_or(false);
    let mut cmd = if is_script {
        let mut c = Command::new("cmd");
        c.arg("/C").arg(exe);
        c
    } else {
        Command::new(exe)
    };
    cmd.args(["usage", "--json"])
        // agy checks for updates at most every 15 minutes and does it in a detached
        // background process. On Windows that process opens its own console window,
        // which CREATE_NO_WINDOW below cannot hide. Only the exact value "true" is honoured.
        .env("AGY_CLI_DISABLE_AUTO_UPDATE", "true")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

fn agy() -> Option<Provider> {
    let exe = find_agy()?;
    let mut p = Provider::new("agy", "Antigravity");

    let child = match agy_command(&exe).spawn() {
        Ok(c) => c,
        Err(e) => {
            p.error = Some(format!("Could not run agy: {e}"));
            return Some(p);
        }
    };
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(child.wait_with_output());
    });
    let out = match rx.recv_timeout(AGY_TIMEOUT) {
        Ok(Ok(out)) => out,
        Ok(Err(e)) => {
            p.error = Some(format!("agy failed: {e}"));
            return Some(p);
        }
        Err(_) => {
            p.error = Some("agy usage timed out".into());
            return Some(p);
        }
    };

    let j: Value = match serde_json::from_slice(&out.stdout) {
        Ok(j) => j,
        Err(_) => {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            p.error = Some(if err.is_empty() { "Unexpected output from agy usage".into() } else { err });
            return Some(p);
        }
    };
    if let Some(status) = j["status"].as_str() {
        if status != "SUCCESS" {
            p.error = Some(format!("agy usage: {status}"));
            return Some(p);
        }
    }

    for g in j["command"]["data"]["groups"].as_array().into_iter().flatten() {
        let name = g["name"].as_str().unwrap_or("Models");
        let group = name.strip_suffix(" models").or(name.strip_suffix(" Models")).unwrap_or(name).to_string();
        let mut buckets: Vec<&Value> = g["buckets"].as_array().into_iter().flatten().collect();
        buckets.sort_by_key(|b| if b["window"] == "5h" { 0 } else { 1 });
        for b in buckets {
            let label = match b["window"].as_str() {
                Some("5h") => "5-hour".to_string(),
                Some("weekly") => "Weekly".to_string(),
                Some(other) => other.to_string(),
                None => "Limit".to_string(),
            };
            let remaining = b["remaining_fraction"].as_f64().unwrap_or(0.0) * 100.0;
            p.limits.push(limit(Some(group.clone()), label, remaining, parse_time(&b["reset_time"])));
        }
    }
    Some(p)
}
