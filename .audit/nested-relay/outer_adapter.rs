// Test-only outer invocation boundary. No compiler replacement or fallback.
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::Path;
use std::process::{Command, Output, Stdio};

const STREAM: usize = 65536;
const ANCHOR_LIMIT: u64 = 65536;
const TRIP_SIZE: usize = 256;

type Failure = &'static str;

fn label_ok(label: &str) -> bool {
    !label.is_empty() && label.len() <= 48
        && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn exclusive(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    // Persist each directory entry for the local filesystem as well.
    File::open(path.parent().unwrap())?.sync_all()
}

fn clear_trip() -> Vec<u8> {
    let mut bytes = b"outer-clear-v1\n".to_vec();
    bytes.resize(TRIP_SIZE, 0);
    bytes
}

fn trip(root: &Path) -> Result<Vec<u8>, Failure> {
    let mut bytes = Vec::new();
    let path = root.join("records/trip");
    if !path.symlink_metadata().map_err(|_| "outer-trip-read")?.file_type().is_file() {
        return Err("outer-trip-kind");
    }
    File::open(path).map_err(|_| "outer-trip-read")?
        .take((TRIP_SIZE + 1) as u64).read_to_end(&mut bytes)
        .map_err(|_| "outer-trip-read")?;
    if bytes.len() != TRIP_SIZE { return Err("outer-trip-size"); }
    Ok(bytes)
}

fn fault(root: &Path, label: &str, code: Failure) {
    // The independently reserved fixed-size trip record exists before calls.
    // Never create a new inode or refund/clear a trip on failure. If marking
    // cannot be proven, make the entire Rust test process fail nonrecoverably;
    // outer owner must reject process failure or missing evidence.
    let mark = (|| -> Result<(), Failure> {
        if !root.is_absolute() { return Err("authority-path"); }
        if trip(root)? != clear_trip() { return Ok(()); }
        let safe = if label_ok(label) { label } else { "invalid-label" };
        let mut bytes = format!("FAULT-outer-v1\n{safe}\n{code}\n").into_bytes();
        bytes.resize(TRIP_SIZE, 0);
        let mut file = OpenOptions::new().write(true).open(root.join("records/trip"))
            .map_err(|_| "outer-trip-write")?;
        file.write_all(&bytes).map_err(|_| "outer-trip-write")?;
        file.sync_all().map_err(|_| "outer-trip-sync")
    })();
    if mark.is_err() {
        // Not a compiler exit or recoverable assertion outcome.
        std::process::exit(126);
    }
}

struct Anchor {
    session: String,
    sha: String,
    python: String,
    relay: String,
    labels: Vec<String>,
}

impl Anchor {
    fn read(root: &Path) -> Result<Self, Failure> {
        let mut raw = Vec::new();
        File::open(root.join("anchor")).map_err(|_| "anchor-missing")?
            .take(ANCHOR_LIMIT + 1).read_to_end(&mut raw).map_err(|_| "anchor-read")?;
        if raw.len() as u64 > ANCHOR_LIMIT { return Err("anchor-limit"); }
        let text = std::str::from_utf8(&raw).map_err(|_| "anchor-schema")?;
        if !text.ends_with('\n') { return Err("anchor-schema"); }
        let fields: Vec<_> = text.lines().collect();
        if fields.len() < 6 || fields.len() > 137 || fields[0] != "outer-authority-v1"
            || ![fields[1], fields[3], fields[4]].iter().all(|p| Path::new(p).is_absolute()
                && p.len() <= 4096 && !p.contains('\0'))
            || fields[2].len() != 64
            || !fields[2].bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            || !fields[5..].iter().all(|x| label_ok(x))
            || !fields[5..].windows(2).all(|pair| pair[0] < pair[1]) {
            return Err("anchor-schema");
        }
        Ok(Self {
            session: fields[1].into(), sha: fields[2].into(),
            python: fields[3].into(), relay: fields[4].into(),
            labels: fields[5..].iter().map(|x| (*x).into()).collect(),
        })
    }
}

struct Attempt<'a> {
    root: &'a Path,
    label: &'a str,
    anchor: Anchor,
    done: bool,
}

impl<'a> Attempt<'a> {
    fn begin(root: &'a Path, label: &'a str) -> Result<Self, Failure> {
        let result = (|| {
            if !root.is_absolute() { return Err("authority-path"); }
            if trip(root)? != clear_trip() { return Err("outer-prior-fault"); }
            let anchor = Anchor::read(root)?;
            if !label_ok(label) || !anchor.labels.iter().any(|id| id == label) {
                return Err("outer-unexpected");
            }
            let start = root.join("records").join(format!("{label}.start"));
            let bytes = format!("outer-attempt-v1\n{}\n{label}\nstart\n", anchor.sha);
            exclusive(&start, bytes.as_bytes()).map_err(|err| {
                if err.kind() == std::io::ErrorKind::AlreadyExists { "outer-duplicate" }
                else { "outer-start-write" }
            })?;
            Ok(Self { root, label, anchor, done: false })
        })();
        if let Err(code) = result { fault(root, label, code); }
        result
    }

    fn commit(&mut self) -> Result<(), Failure> {
        let bytes = format!("outer-attempt-v1\n{}\n{}\ndone\n", self.anchor.sha, self.label);
        let path = self.root.join("records").join(format!("{}.done", self.label));
        exclusive(&path, bytes.as_bytes()).map_err(|_| "outer-done-write")?;
        self.done = true;
        Ok(())
    }
}

impl Drop for Attempt<'_> {
    fn drop(&mut self) {
        if !self.done { fault(self.root, self.label, "outer-incomplete"); }
    }
}

pub struct Startup {
    pub python: String,
    pub relay: String,
    pub session: String,
    pub plan_sha: String,
    pub target: String,
    pub cwd: String,
    pub args: Vec<String>,
}

// The caller receives root/label from the independently assigned invocation
// authority, NOT from the possibly absent/malformed relay startup configuration.
// Startup is evaluated only AFTER the durable attempt begins.
pub fn guarded_output(
    authority: &Path,
    label: &str,
    startup: impl FnOnce() -> Result<Startup, Failure>,
) -> Result<Output, Failure> {
    let mut attempt = Attempt::begin(authority, label)?;
    let result = (|| {
        let config = startup()?;
        let a = &attempt.anchor;
        if (config.python.as_str(), config.relay.as_str(), config.session.as_str(), config.plan_sha.as_str())
            != (a.python.as_str(), a.relay.as_str(), a.session.as_str(), a.sha.as_str())
            || !Path::new(&config.target).is_absolute() || !Path::new(&config.cwd).is_absolute() {
            return Err("startup-identity");
        }
        // No fallback, shell, PATH search or target substitution.
        let mut command = Command::new(&config.python);
        command.args(["-I", "-B", &config.relay, "run", &config.session, &config.plan_sha, label])
            .arg(&config.target).args(&config.args).current_dir(&config.cwd).env_clear();
        let output = command.output().map_err(|_| "run-spawn")?;
        if output.stdout.len() > STREAM || output.stderr.len() > STREAM {
            return Err("outer-output-bound");
        }
        let code = output.status.code().or_else(|| output.status.signal().map(|v| -v))
            .ok_or("outer-exit")?;
        // ACK is not a target retry. A genuine exit 125 is distinguished by
        // the inner delivered receipt, not by a status/diagnostic heuristic.
        let mut ack = Command::new(&config.python);
        ack.args(["-I", "-B", &config.relay, "ack", &config.session, &config.plan_sha, label])
            .args([code.to_string(), output.stdout.len().to_string(), output.stderr.len().to_string()])
            .current_dir(&config.cwd).env_clear().stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
        let mut child = ack.spawn().map_err(|_| "ack-spawn")?;
        let written = (|| {
            let mut stdin = child.stdin.take().ok_or("ack-pipe")?;
            stdin.write_all(&output.stdout).map_err(|_| "ack-write")?;
            stdin.write_all(&output.stderr).map_err(|_| "ack-write")
        })();
        let status = child.wait().map_err(|_| "ack-wait")?;
        if written.is_err() || !status.success() { return Err("ack-failed"); }
        attempt.commit()?;
        Ok(output)
    })();
    if let Err(code) = result { fault(authority, label, code); }
    result
}
