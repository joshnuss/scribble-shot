//! Linux integration through existing tools (ADR 0004): capture, clipboard, and Tailscale.
//! Every function here blocks; call it from `spawn_blocking` in async code.

use std::io::Write;
use std::net::IpAddr;
use std::path::PathBuf;
use std::process::{Command, Stdio};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Session {
    Wayland,
    X11,
    None,
}

pub fn session() -> Session {
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        Session::Wayland
    } else if std::env::var_os("DISPLAY").is_some() {
        Session::X11
    } else {
        Session::None
    }
}

pub fn has(tool: &str) -> bool {
    std::env::var_os("PATH").map(|p| std::env::split_paths(&p).any(|d| d.join(tool).is_file())).unwrap_or(false)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureMode {
    Region,
    Window,
    Screen,
}

impl std::str::FromStr for CaptureMode {
    type Err = String;
    fn from_str(s: &str) -> Result<Self, String> {
        match s {
            "region" => Ok(CaptureMode::Region),
            "window" => Ok(CaptureMode::Window),
            "screen" => Ok(CaptureMode::Screen),
            _ => Err(format!("unknown capture mode {s:?}; use region, window, or screen")),
        }
    }
}

/// A capture command: tools to check for and a shell-free argv, with `{out}` replaced by the file.
struct Recipe {
    needs: &'static [&'static str],
    argv: Vec<String>,
}

fn recipes(session: Session, mode: CaptureMode, pointer: bool) -> Vec<Recipe> {
    use CaptureMode::*;
    let r = |needs: &'static [&'static str], argv: &[&str]| Recipe {
        needs,
        argv: argv.iter().map(|s| s.to_string()).collect(),
    };
    let mut out = Vec::new();
    if session == Session::Wayland {
        match mode {
            Region => out.push(r(&["grim", "slurp"], &["sh", "-c", "grim -g \"$(slurp)\" \"$0\"", "{out}"])),
            Screen => out.push(r(&["grim"], &["grim", "{out}"])),
            Window => {}
        }
    }
    let spectacle_flag = match mode {
        Region => "-r",
        Window => "-a",
        Screen => "-f",
    };
    let mut spectacle = vec!["spectacle", "-b", "-n", spectacle_flag, "-o", "{out}"];
    let mut gnome = vec!["gnome-screenshot", "-f", "{out}"];
    match mode {
        Region => gnome.push("-a"),
        Window => gnome.push("-w"),
        Screen => {}
    }
    if pointer {
        spectacle.push("-p");
        if mode != Region {
            gnome.push("-p");
        }
    }
    out.push(r(&["spectacle"], &spectacle));
    out.push(r(&["gnome-screenshot"], &gnome));
    if session == Session::X11 {
        match mode {
            Region => {
                out.push(r(&["maim"], &["maim", "-s", "{out}"]));
                out.push(r(&["scrot"], &["scrot", "-s", "{out}"]));
                out.push(r(&["import"], &["import", "{out}"]));
            }
            Window => {
                out.push(r(&["maim", "xdotool"], &["sh", "-c", "maim -i \"$(xdotool getactivewindow)\" \"$0\"", "{out}"]));
                out.push(r(&["scrot"], &["scrot", "-u", "{out}"]));
                out.push(r(
                    &["import", "xdotool"],
                    &["sh", "-c", "import -window \"$(xdotool getactivewindow)\" \"$0\"", "{out}"],
                ));
            }
            Screen => {
                out.push(r(&["maim"], &["maim", "{out}"]));
                out.push(r(&["scrot"], &["scrot", "{out}"]));
                out.push(r(&["import"], &["import", "-window", "root", "{out}"]));
            }
        }
    }
    out
}

/// Runs the first installed capture tool after `delay_secs`. A tool that fails (usually because the
/// user cancelled the selection) ends the capture rather than prompting again with the next tool.
/// `pointer` asks tools that support it (spectacle, gnome-screenshot) to include the mouse pointer.
pub fn capture(mode: CaptureMode, delay_secs: u64, pointer: bool) -> Result<Vec<u8>, String> {
    let session = session();
    if session == Session::None {
        return Err("no graphical session (neither WAYLAND_DISPLAY nor DISPLAY is set)".into());
    }
    let recipe = recipes(session, mode, pointer)
        .into_iter()
        .find(|r| r.needs.iter().all(|t| has(t)))
        .ok_or_else(|| format!("no screenshot tool found for {mode:?} on {session:?}; run `scribbleshot doctor`"))?;
    let out: PathBuf = std::env::temp_dir().join(format!("scribbleshot-{}.png", crate::config::random_hex(6)));
    let argv: Vec<String> = recipe.argv.iter().map(|a| a.replace("{out}", &out.to_string_lossy())).collect();
    std::thread::sleep(std::time::Duration::from_secs(delay_secs.min(60)));
    tracing::info!(tool = %argv[0], ?mode, pointer, "capturing");
    let status = Command::new(&argv[0]).args(&argv[1..]).stdin(Stdio::null()).status();
    let bytes = std::fs::read(&out);
    let _ = std::fs::remove_file(&out);
    match (status, bytes) {
        (Ok(s), Ok(b)) if s.success() && !b.is_empty() => Ok(b),
        (Ok(s), _) => Err(format!("capture cancelled or failed ({} exited with {s})", argv[0])),
        (Err(e), _) => Err(format!("could not run {}: {e}", argv[0])),
    }
}

/// Puts a PNG on the desktop clipboard. `wl-copy` and `xclip` fork and keep serving it after we return.
pub fn clipboard_write_png(png: &[u8]) -> Result<(), String> {
    let argv: &[&str] = match session() {
        Session::Wayland if has("wl-copy") => &["wl-copy", "--type", "image/png"],
        Session::X11 if has("xclip") => &["xclip", "-selection", "clipboard", "-t", "image/png", "-i"],
        Session::Wayland => return Err("wl-copy not found (install wl-clipboard)".into()),
        Session::X11 => return Err("xclip not found".into()),
        Session::None => return Err("no graphical session for the clipboard".into()),
    };
    // The forked helper inherits stdout/stderr, so they must not be pipes we wait on.
    let mut child = Command::new(argv[0])
        .args(&argv[1..])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("run {}: {e}", argv[0]))?;
    child.stdin.take().unwrap().write_all(png).map_err(|e| format!("write to {}: {e}", argv[0]))?;
    let status = child.wait().map_err(|e| e.to_string())?;
    if status.success() { Ok(()) } else { Err(format!("{} exited with {status}", argv[0])) }
}

/// Reads the first image type on the desktop clipboard.
pub fn clipboard_read_image() -> Result<Vec<u8>, String> {
    let wayland = match session() {
        Session::Wayland if has("wl-paste") => true,
        Session::X11 if has("xclip") => false,
        _ => return Err("no clipboard tool for this session (need wl-paste or xclip)".into()),
    };
    let run = |args: &[&str]| -> Result<Vec<u8>, String> {
        let out = Command::new(args[0]).args(&args[1..]).stderr(Stdio::null()).output().map_err(|e| e.to_string())?;
        if out.status.success() { Ok(out.stdout) } else { Err(format!("{} exited with {}", args[0], out.status)) }
    };
    let types = if wayland {
        run(&["wl-paste", "--list-types"])
    } else {
        run(&["xclip", "-selection", "clipboard", "-t", "TARGETS", "-o"])
    }
    .unwrap_or_default();
    let types = String::from_utf8_lossy(&types);
    let preferred = ["image/png", "image/jpeg", "image/webp", "image/bmp", "image/gif"];
    let mime =
        preferred.iter().find(|p| types.lines().any(|l| l.trim() == **p)).ok_or("the clipboard does not contain an image")?;
    let bytes = if wayland {
        run(&["wl-paste", "--no-newline", "--type", mime])?
    } else {
        run(&["xclip", "-selection", "clipboard", "-t", mime, "-o"])?
    };
    if bytes.is_empty() { Err("the clipboard image is empty".into()) } else { Ok(bytes) }
}

pub fn tailscale_ipv4() -> Option<IpAddr> {
    let out = Command::new("tailscale").args(["ip", "-4"]).stderr(Stdio::null()).output().ok()?;
    String::from_utf8_lossy(&out.stdout).lines().next()?.trim().parse().ok()
}

pub fn tailscale_dns_name() -> Option<String> {
    let out = Command::new("tailscale").args(["status", "--json"]).stderr(Stdio::null()).output().ok()?;
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).ok()?;
    let name = v["Self"]["DNSName"].as_str()?.trim_end_matches('.');
    (!name.is_empty()).then(|| name.to_string())
}

pub fn doctor() -> String {
    let mut s = format!("session: {:?}\n", session());
    for tool in [
        "tailscale",
        "wl-copy",
        "wl-paste",
        "xclip",
        "grim",
        "slurp",
        "spectacle",
        "gnome-screenshot",
        "maim",
        "scrot",
        "import",
        "xdotool",
    ] {
        s += &format!("{tool:>17}: {}\n", if has(tool) { "found" } else { "-" });
    }
    s += &format!("tailscale ipv4: {}\n", tailscale_ipv4().map(|i| i.to_string()).unwrap_or("-".into()));
    s += &format!("tailscale name: {}\n", tailscale_dns_name().unwrap_or("-".into()));
    s
}
