//! HarmonicBus assembly host: wires the phase-1 libraries into runnable
//! roles. Contract sources: docs/ffi.md (split engine, FnMut pull, 1 Hz
//! `events()` polling, RT zero-allocation) and docs/protocol.md §0–3
//! (including the 2026-10-26 rulings).
//!
//! # Role wiring
//!
//! * `receiver` — main thread owns the [`hb_core::engine::ReceiverEngine`]
//!   (UDP feeding, control mutations, 1 Hz `events()`/`stats()` printing); a
//!   UDP thread forwards [`hb_net::AudioSocket`] datagrams over a channel;
//!   the WASAPI playback worker pulls through an `FnMut` closure holding
//!   [`hb_core::engine::ReceiverRt`] and calling `mix_into` (docs/ffi.md
//!   pull-topology contract). Ctrl-C sends `bye` to every live source, then
//!   tears everything down.
//! * `sender` — the capture callback (RT thread) only pushes into a
//!   preallocated SPSC ring ([`pcm_ring`]); the sender thread pops chunks,
//!   packs them with `SenderEngine::push_pcm` and ships them via UDP; the
//!   main thread drives [`hb_net::ControlClient`] events and 1 Hz stats.
//!   Session resume keeps the engine (and its seq space) alive across
//!   reconnects inside the grace window (protocol §1).
//! * `selftest` — the automated end-to-end gate over real 127.0.0.1 UDP
//!   with no audio devices ([`selftest`]); `--live` swaps in real devices
//!   for a manual latency bench.
//!
//! # RT discipline
//!
//! Audio callbacks never allocate, lock or log: the playback pull only calls
//! `mix_into` on a pre-zeroed slice; the capture callback only pushes into
//! the SPSC ring. `selftest` verifies the zero-allocation claim mechanically
//! with a per-thread counting global allocator ([`alloc_counter`]).
//!
//! # Graceful shutdown
//!
//! `receiver`/`sender` install a Ctrl-C handler (ctrlc crate) that flags the
//! main loop; teardown sends `bye` and drops handles. `selftest` runs to
//! completion on its own schedule.

mod alloc_counter;
mod browse;
mod pace;
mod pcm_ring;
mod receiver;
mod selftest;
mod sender;

use std::net::{IpAddr, SocketAddr};
use std::process::ExitCode;

use clap::{CommandFactory, Parser, Subcommand, ValueEnum};

#[derive(Parser)]
#[command(
    name = "hb_host",
    version,
    about = "HarmonicBus LAN audio aggregation host"
)]
struct Cli {
    /// List loopback-capturable render devices and exit.
    #[arg(long, exclusive = true)]
    list_devices: bool,
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Aggregate senders' audio to this machine's default output.
    Receiver {
        /// Display name (announced by the receiver, engine source label).
        #[arg(long)]
        name: Option<String>,
        /// Jitter-buffer target preset (protocol §3).
        #[arg(long, value_enum, default_value_t = JitterPreset::Wired)]
        jitter: JitterPreset,
        /// Group to serve (protocol §1「群组」); omit for the default group.
        #[arg(long)]
        group: Option<String>,
        /// Password protecting this group; omit for an open group. Senders
        /// must pass the same value to join.
        #[arg(long)]
        group_password: Option<String>,
    },
    /// Stream this machine's system audio (WASAPI loopback) to a receiver.
    Sender {
        /// Receiver control endpoint, IP or IP:port (default port 46000).
        #[arg(long)]
        peer: String,
        /// Display name sent in `hello`.
        #[arg(long)]
        name: Option<String>,
        /// Capture this named render device instead of the default.
        #[arg(long)]
        device: Option<String>,
        /// Group to join (protocol §1「群组」); omit for the default group.
        #[arg(long)]
        group: Option<String>,
        /// Password for a protected group; omit when the group is open.
        #[arg(long)]
        group_password: Option<String>,
        /// 合成音源：不打开声卡，直接以实时节拍推全零 PCM。
        ///
        /// 用于无声诊断：包照样 400pps 流动、接收端播放回调照样跑，
        /// 但 PC 与平板都不会发出任何声音。
        #[arg(long)]
        synthetic: bool,
        /// Insert a PROBE pulse every N audio packets (0 = off) for latency
        /// benches; each pulse is one extra 1-frame packet (protocol §2).
        #[arg(long, default_value_t = 0)]
        probe_every: u32,
    },
    /// Automated end-to-end gate (no audio devices; real UDP loopback).
    Selftest {
        /// Shorter run; all assertions still apply.
        #[arg(long)]
        quick: bool,
        /// Real-device latency bench: loopback capture → engine → default
        /// output, PROBE echo timing printed for manual verification.
        #[arg(long)]
        live: bool,
        /// Multi-source long-run soak (device-free, real 127.0.0.1 UDP).
        /// Prints working-set and allocation trends; exits non-zero on any
        /// failed assertion. Gate invocation:
        /// `selftest --soak --sources 8 --minutes 10`.
        #[arg(long, conflicts_with_all = ["quick", "live"])]
        soak: bool,
        /// Number of concurrent simulated sources (1..=8).
        #[arg(long, default_value_t = 8, requires = "soak")]
        sources: usize,
        /// Soak duration in minutes (e.g. 480 for the overnight run).
        #[arg(long, default_value_t = 10, requires = "soak")]
        minutes: u64,
    },
    /// Discovery diagnostic: probe UDP broadcast and print what answers
    /// (checks whether a running receiver is discoverable from this machine).
    Browse {
        /// How long to browse before exiting (seconds).
        #[arg(long, default_value_t = 30)]
        seconds: u64,
        /// Browse as this group ("" = default); other groups stay invisible.
        #[arg(long)]
        group: Option<String>,
    },
}

#[derive(ValueEnum, Clone, Copy, Debug, PartialEq)]
enum JitterPreset {
    /// 15 ms target (wired LAN).
    Wired,
    /// 40 ms target (5 GHz WiFi).
    Wifi,
    /// 连续自适应（起烋 20ms，AIMD 在 12–60ms 内选）。
    Auto,
}

impl JitterPreset {
    fn target_ms(self) -> f32 {
        match self {
            JitterPreset::Wired => hb_core::types::WIRED_TARGET_MS,
            JitterPreset::Wifi => hb_core::types::WIFI_TARGET_MS,
            JitterPreset::Auto => hb_core::engine::AUTO_START_MS,
        }
    }

    /// 是否走自适应档。
    fn is_auto(self) -> bool {
        matches!(self, JitterPreset::Auto)
    }
}

/// Parse `IP` / `IP:port` / `[IPv6]:port` (default port: TCP control 46000).
fn parse_peer(s: &str) -> Result<SocketAddr, String> {
    let s = s.trim();
    if let Ok(ip) = s.parse::<IpAddr>() {
        return Ok(SocketAddr::new(ip, hb_net::CTRL_PORT));
    }
    if let Some(rest) = s.strip_prefix('[') {
        let (ip, tail) = rest
            .split_once(']')
            .ok_or_else(|| format!("bad --peer {s:?}: missing ']'"))?;
        let ip: IpAddr = ip.parse().map_err(|_| format!("bad IP in --peer {s:?}"))?;
        let port = tail
            .strip_prefix(':')
            .ok_or_else(|| format!("bad --peer {s:?}: expected [IP]:port"))?
            .parse::<u16>()
            .map_err(|_| format!("bad port in --peer {s:?}"))?;
        return Ok(SocketAddr::new(ip, port));
    }
    let (ip, port) = s
        .rsplit_once(':')
        .ok_or_else(|| format!("bad --peer {s:?}: expected IP[:port]"))?;
    let ip: IpAddr = ip.parse().map_err(|_| format!("bad IP in --peer {s:?}"))?;
    let port: u16 = port
        .parse()
        .map_err(|_| format!("bad port in --peer {s:?}"))?;
    Ok(SocketAddr::new(ip, port))
}

fn list_devices() -> Result<(), String> {
    let names = hb_audio_win::list_capture_devices().map_err(|e| e.to_string())?;
    if names.is_empty() {
        println!("no active render devices found");
        return Ok(());
    }
    for (i, n) in names.iter().enumerate() {
        println!("{i}: {n}");
    }
    Ok(())
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    if cli.list_devices {
        return finish(list_devices());
    }
    let res = match &cli.command {
        None => {
            let _ = Cli::command().print_help();
            Ok(())
        }
        Some(Command::Receiver {
            name,
            jitter,
            group,
            group_password,
        }) => receiver::run(
            name.as_deref(),
            jitter.target_ms(),
            jitter.is_auto(),
            group.as_deref().unwrap_or(""),
            group_password.as_deref().unwrap_or(""),
        ),
        Some(Command::Sender {
            peer,
            name,
            device,
            group,
            group_password,
            probe_every,
            synthetic,
        }) => match parse_peer(peer) {
            Ok(p) => sender::run(
                p,
                name.as_deref(),
                device.as_deref(),
                *synthetic,
                *probe_every,
                group.as_deref().unwrap_or(""),
                group_password.as_deref().unwrap_or(""),
            ),
            Err(e) => Err(e),
        },
        Some(Command::Selftest {
            quick,
            live,
            soak,
            sources,
            minutes,
        }) => {
            if *soak {
                selftest::run_soak(*sources, *minutes)
            } else {
                selftest::run(*quick, *live)
            }
        }
        Some(Command::Browse { seconds, group }) => {
            browse::run(*seconds, group.as_deref().unwrap_or(""))
        }
    };
    finish(res)
}

fn finish(res: Result<(), String>) -> ExitCode {
    match res {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_parsing() {
        let p = parse_peer("192.168.1.9").unwrap();
        assert_eq!(p.port(), hb_net::CTRL_PORT);
        let p = parse_peer("127.0.0.1:47000").unwrap();
        assert_eq!(p.to_string(), "127.0.0.1:47000");
        let p = parse_peer("[::1]:46001").unwrap();
        assert_eq!(p.ip().to_string(), "::1");
        assert_eq!(p.port(), 46001);
        let p = parse_peer(" ::1 ").unwrap();
        assert_eq!(p.port(), hb_net::CTRL_PORT);
        assert!(parse_peer("no;pe").is_err());
        assert!(parse_peer("1.2.3.4:99999").is_err());
    }

    #[test]
    fn jitter_presets_match_contract() {
        assert_eq!(JitterPreset::Wired.target_ms(), 15.0);
        assert_eq!(JitterPreset::Wifi.target_ms(), 40.0);
    }

    #[test]
    fn soak_gate_cli_parses_exact_invocation() {
        let cli = Cli::try_parse_from([
            "hb_host",
            "selftest",
            "--soak",
            "--sources",
            "8",
            "--minutes",
            "10",
        ])
        .unwrap();
        match cli.command {
            Some(Command::Selftest {
                soak,
                sources,
                minutes,
                quick,
                live,
            }) => {
                assert!(soak);
                assert_eq!(sources, 8);
                assert_eq!(minutes, 10);
                assert!(!quick && !live);
            }
            other => panic!("unexpected command: {other:?}"),
        }
    }
}
