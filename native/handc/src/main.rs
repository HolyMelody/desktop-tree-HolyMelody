// handc —— 常驻手的原生客户端。一条命名管道、一行 JSON 进，一行 JSON 出。
//
// 为什么要有它：
//   常驻手（hand.ps1 -Serve）把"引擎"留在内存里，但调用侧如果还是 `pwsh -File hand.ps1`，
//   每步仍要付 2.2–4.0 s 的解释器启动。Rust 静态二进制的启动是毫秒级，于是单步从秒回到几十毫秒。
//
// 用法：
//   handc --json '{"op":"ping"}'
//   handc --json '{"op":"locate","window":"w-123","name":"关闭"}'
//   handc --batch                     # 从 stdin 连续读 JSON 行，逐个发、逐个打印
//   handc --pipe desktop-tree-hand --json '...'   # 换管道名
//
// 退出码：0 正常；2 连不上；3 写失败；4 对端关闭；5 读失败；64 参数不对。
// 说明：hand 服务端是 Byte 模式、单实例，所以一次只允许一个客户端；用完即关，不留连接。

use std::env;
use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::process::exit;

fn main() {
    let mut pipe = String::from("desktop-tree-hand");
    let mut payload: Option<String> = None;
    let mut batch = false;
    let mut spawn_bench: Option<usize> = None;
    let mut noop = false;

    let args: Vec<String> = env::args().skip(1).collect();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--pipe" => {
                i += 1;
                if i < args.len() {
                    pipe = args[i].clone();
                }
            }
            "--json" => {
                i += 1;
                if i < args.len() {
                    payload = Some(args[i].clone());
                }
            }
            "--batch" => batch = true,
            // 只做参数解析就退出：用来把"进程启动"从"管道往返"里剥出来。
            "--noop" => noop = true,
            // 从原生父进程连续拉起 N 次自己，量"进程启动 + 一次往返"的真实成本。
            // 从 pwsh 里量会被宿主开销污染（实测同一调用在 pwsh 下 80–200 ms）。
            "--spawn-bench" => {
                i += 1;
                if i < args.len() {
                    spawn_bench = args[i].parse().ok();
                }
            }
            "-h" | "--help" => {
                println!("handc --json '<json>' | --batch | --spawn-bench <N> [--pipe <name>]");
                return;
            }
            other => payload = Some(other.to_string()),
        }
        i += 1;
    }

    if noop && spawn_bench.is_none() {
        println!();
        return;
    }

    if let Some(n) = spawn_bench {
        let exe = env::current_exe().expect("current_exe");
        let req = payload.unwrap_or_else(|| "{\"op\":\"ping\"}".to_string());
        let mut times: Vec<u128> = Vec::new();
        for _ in 0..n {
            let t = std::time::Instant::now();
            let out = if noop {
                std::process::Command::new(&exe).arg("--noop").output()
            } else {
                std::process::Command::new(&exe)
                    .arg("--pipe")
                    .arg(&pipe)
                    .arg("--json")
                    .arg(&req)
                    .output()
            };
            let ms = t.elapsed().as_millis();
            match out {
                Ok(o) if o.status.success() => times.push(ms),
                Ok(o) => {
                    eprintln!("child failed: {:?}", o.status);
                    exit(6);
                }
                Err(e) => {
                    eprintln!("spawn failed: {}", e);
                    exit(7);
                }
            }
        }
        times.sort();
        let sum: u128 = times.iter().sum();
        println!(
            "{{\"n\":{},\"minMs\":{},\"medianMs\":{},\"maxMs\":{},\"avgMs\":{}}}",
            n,
            times[0],
            times[times.len() / 2],
            times[times.len() - 1],
            sum / (times.len() as u128)
        );
        return;
    }

    if payload.is_none() && !batch {
        let mut s = String::new();
        if std::io::stdin().read_line(&mut s).is_ok() {
            let t = s.trim();
            if !t.is_empty() {
                payload = Some(t.to_string());
            }
        }
    }
    if payload.is_none() && !batch {
        eprintln!("usage: handc --json '<json>' | --batch [--pipe <name>]");
        exit(64);
    }

    let path = format!(r"\\.\pipe\{}", pipe);
    let f = match OpenOptions::new().read(true).write(true).open(&path) {
        Ok(f) => f,
        Err(e) => {
            eprintln!(
                "connect failed: {} ({}). start it first: pwsh -NoProfile -File hand.ps1 -Serve",
                e, path
            );
            exit(2);
        }
    };
    let mut w = BufWriter::new(f.try_clone().expect("pipe clone"));
    let mut r = BufReader::new(f);

    if batch {
        let stdin = std::io::stdin();
        for line in stdin.lock().lines() {
            let line = match line {
                Ok(l) => l,
                Err(_) => break,
            };
            let t = line.trim();
            if t.is_empty() {
                continue;
            }
            if writeln!(w, "{}", t).and_then(|_| w.flush()).is_err() {
                eprintln!("write failed");
                exit(3);
            }
            let mut reply = String::new();
            match r.read_line(&mut reply) {
                Ok(0) => {
                    eprintln!("no reply (server closed)");
                    exit(4);
                }
                Ok(_) => {
                    print!("{}", reply);
                    let _ = std::io::stdout().flush();
                }
                Err(e) => {
                    eprintln!("read failed: {}", e);
                    exit(5);
                }
            }
        }
        return;
    }

    let p = payload.unwrap();
    if writeln!(w, "{}", p).and_then(|_| w.flush()).is_err() {
        eprintln!("write failed");
        exit(3);
    }
    let mut line = String::new();
    match r.read_line(&mut line) {
        Ok(0) => {
            eprintln!("no reply (server closed)");
            exit(4);
        }
        Ok(_) => print!("{}", line),
        Err(e) => {
            eprintln!("read failed: {}", e);
            exit(5);
        }
    }
}