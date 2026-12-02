// Standalone std-only first-party synthetic test; not a compiler or Mesh build.
mod outer_adapter;
use outer_adapter::{guarded_output, Startup};
use std::env;
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::Path;
use std::process::{self, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const STREAM: usize = 65536;
const REFUSED: i32 = 125;
extern "C" {
    fn setsid() -> i32;
    fn getsid(pid: i32) -> i32;
    fn getpgrp() -> i32;
    fn raise(sig: i32) -> i32;
}

fn write_pattern(out: bool, count: usize) {
    assert!(count <= STREAM + 1);
    let value = if out { 0xff } else { 0x00 };
    let bytes = vec![value; count];
    if out {
        let mut stream = io::stdout().lock();
        stream.write_all(&bytes).unwrap();
        stream.flush().unwrap();
    } else {
        let mut stream = io::stderr().lock();
        stream.write_all(&bytes).unwrap();
        stream.flush().unwrap();
    }
}

fn wait_file(path: &str) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !Path::new(path).exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(5));
    }
    assert!(Path::new(path).exists(), "fixture gate timeout");
}

fn target(args: &[String]) -> i32 {
    assert_eq!(env::var("RELAY_TEST_MARKER").unwrap(), "fixed-synthetic");
    assert_eq!(fs::read("input.txt").unwrap(), b"exact-project\n");
    match args[0].as_str() {
        "emit" => {
            write_pattern(true, args[1].parse().unwrap());
            write_pattern(false, args[2].parse().unwrap());
            args[3].parse().unwrap()
        }
        "gate" => {
            wait_file(&args[1]);
            write_pattern(true, STREAM);
            write_pattern(false, STREAM);
            0
        }
        "proof" => {
            File::create(&args[1]).unwrap().write_all(&[0x70; 4096]).unwrap();
            write_pattern(true, 16);
            0
        }
        "signal" => {
            write_pattern(true, 3);
            write_pattern(false, 5);
            unsafe { raise(15); }
            2
        }
        "timeout" => {
            thread::sleep(Duration::from_secs(4));
            0
        }
        "owner" => {
            let ready = &args[1];
            let mut child = Command::new(env::current_exe().unwrap());
            child.args(["detached", ready]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
            // Harmless separately sessioned sleeping child; no service.
            unsafe {
                child.pre_exec(|| {
                    if setsid() < 0 { return Err(io::Error::last_os_error()); }
                    Ok(())
                });
            }
            let child = child.spawn().unwrap();
            wait_file(ready);
            let deadline = Instant::now() + Duration::from_secs(2);
            while fs::read_to_string(ready).unwrap_or_default().len() < 20 && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(5));
            }
            assert!(child.id() > 1);
            write_pattern(true, STREAM + 1);
            thread::sleep(Duration::from_secs(4));
            0
        }
        _ => 2,
    }
}

fn detached(path: &str) {
    let pid = process::id();
    let value = format!("{{\"pid\":{},\"sid\":{},\"pgrp\":{}}}", pid, unsafe { getsid(0) }, unsafe { getpgrp() });
    fs::write(path, value).unwrap();
    thread::sleep(Duration::from_secs(10));
}

fn caller(args: &[String]) -> i32 {
    // python, relay, session, plan SHA, label, expected refusal or "complete",
    // target absolute path, target args. No command lookup or shell.
    let common = [&args[0], &args[1], &args[2], &args[3], &args[4]];
    let mut cmd = Command::new(common[0]);
    cmd.args(["-I", "-B", common[1], "run", common[2], common[3], common[4]])
        .args(&args[6..]).env_clear();
    // This is the actual Rust nested capture whose buffers are being bounded.
    let result = cmd.output().expect("bounded relay spawn");
    let code = result.status.code().unwrap_or_else(|| -result.status.signal().unwrap());
    assert!(result.stdout.len() <= STREAM && result.stderr.len() <= STREAM, "capture bound");
    if args[5] == "unacknowledged" {
        assert_eq!(code, 0);
        assert_eq!(result.stdout, vec![0xff; 7]);
        assert_eq!(result.stderr, vec![0; 9]);
        println!("{} unacknowledged outer=0", common[4]);
        return 0;
    }
    if args[5] != "complete" {
        assert_eq!(code, REFUSED);
        assert!(result.stdout.is_empty());
        assert_eq!(result.stderr, format!("NESTED_RELAY_REFUSED:{}\n", args[5]).as_bytes());
        // Deliberately return outer success. External ledger must still reject.
        println!("{} refused {} outer=0", common[4], args[5]);
        return 0;
    }

    // Ack authenticates exact raw bytes and status observed by Command::output.
    // No dependencies; bounded stdin, no duplicate retained artifact.
    let mut ack = Command::new(common[0]);
    ack.args(["-I", "-B", common[1], "ack", common[2], common[3], common[4]])
       .args([code.to_string(), result.stdout.len().to_string(), result.stderr.len().to_string()])
       .env_clear().stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
    let mut ack = ack.spawn().expect("ack spawn");
    {
        let mut stdin = ack.stdin.take().unwrap();
        stdin.write_all(&result.stdout).unwrap();
        stdin.write_all(&result.stderr).unwrap();
    }
    assert!(ack.wait().unwrap().success(), "relay acknowledgement rejected");
    println!("{} complete {} {} {}", common[4], code, result.stdout.len(), result.stderr.len());
    0
}

fn guarded(args: &[String]) -> i32 {
    // Independent authority path and assigned ID precede all startup config.
    let root = Path::new(&args[0]);
    let label = &args[1];
    let expectation = &args[2];
    let result = guarded_output(root, label, || {
        let config = args.get(3..).ok_or("startup-config")?;
        if config.len() < 6 { return Err("startup-config"); }
        Ok(Startup {
            python: config[0].clone(), relay: config[1].clone(),
            session: config[2].clone(), plan_sha: config[3].clone(),
            target: config[4].clone(), cwd: config[5].clone(), args: config[6..].to_vec(),
        })
    });
    match result {
        Ok(output) => {
            assert_eq!(expectation, "complete");
            let code = output.status.code().unwrap_or_else(|| -output.status.signal().unwrap());
            println!("{label} guarded {code} {} {}", output.stdout.len(), output.stderr.len());
        }
        Err(code) => {
            assert_eq!(expectation, code);
            // Synthetic outer success is intentional: the authority must reject.
            println!("{label} guarded-refused {code} outer=0");
        }
    }
    0
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let rc = match args[1].as_str() {
        "target" => target(&args[2..]),
        "caller" => caller(&args[2..]),
        "guarded" => guarded(&args[2..]),
        "detached" => {
            detached(&args[2]);
            0
        }
        _ => 2,
    };
    process::exit(rc);
}
