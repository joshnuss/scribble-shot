//! Paths, configuration, tokens, and paired devices.

use std::fs;
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const DEFAULT_PORT: u16 = 7717;

#[derive(Debug, Clone)]
pub struct Paths {
    pub config_dir: PathBuf,
    pub data_dir: PathBuf,
}

impl Paths {
    /// `$SCRIBBLESHOT_HOME/{config,data}` when set (tests, development), otherwise the XDG directories.
    pub fn from_env() -> Paths {
        if let Some(home) = std::env::var_os("SCRIBBLESHOT_HOME") {
            let home = PathBuf::from(home);
            return Paths { config_dir: home.join("config"), data_dir: home.join("data") };
        }
        let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_else(|| ".".into()));
        let xdg =
            |var: &str, fallback: &str| std::env::var_os(var).map(PathBuf::from).unwrap_or_else(|| home.join(fallback));
        Paths {
            config_dir: xdg("XDG_CONFIG_HOME", ".config").join("scribbleshot"),
            data_dir: xdg("XDG_DATA_HOME", ".local/share").join("scribbleshot"),
        }
    }

    pub fn docs_dir(&self) -> PathBuf {
        self.data_dir.join("docs")
    }
    pub fn local_token(&self) -> PathBuf {
        self.config_dir.join("local-token")
    }
    pub fn devices(&self) -> PathBuf {
        self.config_dir.join("devices.json")
    }
    pub fn config_file(&self) -> PathBuf {
        self.config_dir.join("config.json")
    }
    pub fn server_id(&self) -> PathBuf {
        self.config_dir.join("server-id")
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Config {
    pub port: u16,
    /// Explicit listen addresses. Empty means 127.0.0.1 plus the Tailscale IPv4 address.
    pub listen: Vec<String>,
    /// Closed documents are deleted after this many days.
    pub retention_days: u64,
    /// Command that opens the desktop editor, given `--doc ID`.
    pub ui_command: String,
}

impl Default for Config {
    fn default() -> Self {
        Config { port: DEFAULT_PORT, listen: Vec::new(), retention_days: 7, ui_command: "scribbleshot-ui".into() }
    }
}

impl Config {
    pub fn load(paths: &Paths) -> Result<Config, String> {
        match fs::read_to_string(paths.config_file()) {
            Ok(s) => serde_json::from_str(&s).map_err(|e| format!("{}: {e}", paths.config_file().display())),
            Err(_) => Ok(Config::default()),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub device_id: String,
    pub name: String,
    pub token_sha256: String,
    pub created_at: String,
}

pub fn load_devices(paths: &Paths) -> Vec<Device> {
    fs::read_to_string(paths.devices()).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
}

pub fn save_devices(paths: &Paths, devices: &[Device]) -> std::io::Result<()> {
    write_private(&paths.devices(), serde_json::to_string_pretty(devices).unwrap().as_bytes())
}

/// Reads the local token, creating it (mode 0600) on first use.
pub fn local_token(paths: &Paths) -> std::io::Result<String> {
    read_or_create(&paths.local_token(), || random_hex(32))
}

pub fn server_id(paths: &Paths) -> std::io::Result<String> {
    read_or_create(&paths.server_id(), || random_hex(8))
}

fn read_or_create(path: &Path, make: impl FnOnce() -> String) -> std::io::Result<String> {
    if let Ok(s) = fs::read_to_string(path) {
        let s = s.trim().to_string();
        if !s.is_empty() {
            return Ok(s);
        }
    }
    let value = make();
    write_private(path, value.as_bytes())?;
    Ok(value)
}

/// Atomically writes a file readable only by the user.
pub fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let dir = path.parent().unwrap();
    fs::create_dir_all(dir)?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    let tmp = path.with_extension("tmp");
    let mut f = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    fs::rename(tmp, path)
}

pub fn random_hex(bytes: usize) -> String {
    let buf: Vec<u8> = (0..bytes).map(|_| rand::random::<u8>()).collect();
    hex(&buf)
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn now_rfc3339() -> String {
    humantime::format_rfc3339_seconds(SystemTime::now()).to_string()
}
