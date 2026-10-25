//! Default-render-device loopback capture worker.
//!
//! One dedicated thread per stream. Event-driven WASAPI: the thread waits on
//! the client event, drains every pending packet and hands each one to the
//! user callback as HB_FORMAT audio. The only syscalls on the steady-state
//! path are the WASAPI event wait and GetBuffer/ReleaseBuffer (inherent to
//! event-driven WASAPI) plus a monotonic clock read on silence timeouts.
//!
//! Loopback quirk handled here: an event-driven loopback stream is not
//! signaled while the render device is silent. The wait timeout keeps the
//! capture timeline alive by synthesizing silence chunks with extrapolated
//! timestamps, so downstream stats/jitter see a continuous stream instead of
//! underrun gaps.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::time::Instant;

use wasapi::{DeviceEnumerator, Direction, SampleType, StreamMode, WasapiError, WaveFormat};

use crate::convert::{InSample, StreamConverter};
use crate::{AudioError, frame_dur_ns};

/// Event wait timeout. Loopback silence handling paces against this; also the
/// upper bound on how long [`crate::CaptureHandle::drop`] can block.
const WAIT_TIMEOUT_MS: u32 = 30;
/// Max synthesized silence chunks (each one engine period) per timeout wakeup.
const MAX_SILENCE_CHUNKS_PER_WAKE: usize = 5;
/// Max packets drained per event; one or two is normal, this is a paranoia
/// bound against a misbehaving engine spinning the thread.
const MAX_DRAIN_PACKETS: usize = 64;

/// User capture callback: HB_FORMAT samples + monotonic ns timestamp.
pub(crate) type PcmCallback = dyn FnMut(&[f32], u64) + Send;

pub(crate) struct CaptureJob {
    pub(crate) device: Option<String>,
    pub(crate) on_pcm: Box<PcmCallback>,
    pub(crate) stop: Arc<AtomicBool>,
    pub(crate) ready: Sender<Result<(), AudioError>>,
}

pub(crate) fn run(job: CaptureJob) {
    let CaptureJob {
        device,
        mut on_pcm,
        stop,
        ready,
    } = job;
    match setup(device.as_deref()) {
        Err(e) => {
            let _ = ready.send(Err(e));
        }
        Ok(mut s) => {
            if s.audio.start_stream().is_err() {
                let _ = ready.send(Err(AudioError::Backend(
                    "loopback capture start_stream failed".to_owned(),
                )));
                return;
            }
            let _ = ready.send(Ok(()));
            stream_loop(&mut s, &mut on_pcm, &stop);
            let _ = s.audio.stop_stream();
        }
    }
}

/// Everything preallocated at setup; the stream loop must not allocate again.
struct CaptureSetup {
    audio: wasapi::AudioClient,
    capture: wasapi::AudioCaptureClient,
    event: wasapi::Handle,
    /// Device block align (bytes per frame in the mix format).
    blockalign: usize,
    converter: StreamConverter,
    /// Raw packet bytes from the capture client (device mix format).
    byte_scratch: Vec<u8>,
    /// Converted HB_FORMAT audio handed to `on_pcm`.
    out_scratch: Vec<f32>,
    /// One engine period of stereo zeros at 48 kHz, filled once here.
    silence: Vec<f32>,
}

fn setup(device: Option<&str>) -> Result<CaptureSetup, AudioError> {
    let hr = wasapi::initialize_mta();
    if hr.is_err() {
        return Err(AudioError::Backend(format!(
            "CoInitializeEx(MTA) failed: {hr}"
        )));
    }
    let enumerator = DeviceEnumerator::new()
        .map_err(|e| AudioError::Backend(format!("device enumerator: {e}")))?;
    let dev = match device {
        None => enumerator
            .get_default_device(&Direction::Render)
            .map_err(|e| AudioError::NoDevice(format!("default render device: {e}")))?,
        Some(name) => enumerator
            .get_device_collection(&Direction::Render)
            .and_then(|c| c.get_device_with_name(name))
            .map_err(|e| AudioError::NoDevice(format!("render device {name:?}: {e}")))?,
    };
    let mut audio = dev
        .get_iaudioclient()
        .map_err(|e| AudioError::Backend(format!("activate audio client: {e}")))?;
    let mix: WaveFormat = audio
        .get_mixformat()
        .map_err(|e| AudioError::Backend(format!("get mix format: {e}")))?;
    let channels = usize::from(mix.get_nchannels());
    let rate = mix.get_samplespersec();
    let bits = mix.get_bitspersample();
    let in_sample = match (mix.get_subformat(), bits) {
        (Ok(SampleType::Float), 32) => InSample::F32,
        (Ok(SampleType::Int), 16) => InSample::S16,
        _ => {
            return Err(AudioError::UnsupportedFormat {
                channels: channels as u16,
                sample_rate: rate,
                bits,
            });
        }
    };
    let (default_period, _min_period) = audio
        .get_device_period()
        .map_err(|e| AudioError::Backend(format!("get device period: {e}")))?;
    // Loopback must run in the engine's mix format verbatim (no autoconvert on
    // loopback streams); conversion to HB_FORMAT happens in the converter.
    // Buffer = 2 engine periods of headroom against scheduling stalls.
    let mode = StreamMode::EventsShared {
        autoconvert: false,
        buffer_duration_hns: 2 * default_period,
    };
    if let Err(first) = audio.initialize_client(&mix, &Direction::Capture, &mode) {
        let fallback = StreamMode::EventsShared {
            autoconvert: false,
            buffer_duration_hns: 0,
        };
        audio
            .initialize_client(&mix, &Direction::Capture, &fallback)
            .map_err(|second| {
                AudioError::Backend(format!(
                    "loopback init: {first} / default-buffer retry: {second}"
                ))
            })?;
    }
    let event = audio
        .set_get_eventhandle()
        .map_err(|e| AudioError::Backend(format!("set event handle: {e}")))?;
    let buffer_frames = audio
        .get_buffer_size()
        .map_err(|e| AudioError::Backend(format!("get buffer size: {e}")))?
        as usize;
    let capture = audio
        .get_audiocaptureclient()
        .map_err(|e| AudioError::Backend(format!("get capture client: {e}")))?;
    let converter = StreamConverter::new(channels, rate, in_sample, buffer_frames)?;
    let blockalign = channels * in_sample.bytes_per_sample();
    let byte_scratch = vec![0u8; buffer_frames * blockalign];
    let out_scratch = vec![0f32; converter.out_frames_bound(buffer_frames) * 2];
    // Engine period expressed in 48 kHz frames: hns * 48_000 / 10_000_000.
    let period_frames = (default_period * 48 / 10_000).max(1) as usize;
    let silence = vec![0f32; period_frames * 2];
    Ok(CaptureSetup {
        audio,
        capture,
        event,
        blockalign,
        converter,
        byte_scratch,
        out_scratch,
        silence,
    })
}

fn stream_loop<F: FnMut(&[f32], u64)>(s: &mut CaptureSetup, on_pcm: &mut F, stop: &AtomicBool) {
    // Monotonic capture timeline in ns: anchored to the WASAPI QPC timestamp
    // of the first real packet, then advanced per emitted frame.
    let mut next_ts: u64 = 0;
    let mut anchor: Option<(u64, Instant)> = None;
    loop {
        if stop.load(Ordering::Relaxed) {
            return;
        }
        match s.event.wait_for_event(WAIT_TIMEOUT_MS) {
            Ok(()) => {
                if !drain(s, on_pcm, stop, &mut next_ts, &mut anchor) {
                    return;
                }
            }
            // Loopback is not signaled while the render device is silent:
            // keep the timeline alive with synthesized silence.
            Err(WasapiError::EventTimeout) => {
                emit_silence(s, on_pcm, &mut next_ts, &mut anchor);
            }
            Err(_) => return, // event/stream invalid
        }
    }
}

/// Drain all pending packets. Returns false when the stream is gone or `stop`
/// was set (caller exits the loop).
fn drain<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    stop: &AtomicBool,
    next_ts: &mut u64,
    anchor: &mut Option<(u64, Instant)>,
) -> bool {
    for _ in 0..MAX_DRAIN_PACKETS {
        if stop.load(Ordering::Relaxed) {
            return false;
        }
        let size = match s.capture.get_next_packet_size() {
            Ok(Some(n)) => n,
            Ok(None) => return true, // exclusive mode packets: not our stream type
            Err(_) => return false,  // stream invalidated (e.g. device removed)
        };
        if size == 0 {
            return true;
        }
        let (frames, info) = match s.capture.read_from_device(&mut s.byte_scratch) {
            Ok(x) => x,
            Err(_) => return false,
        };
        if frames == 0 {
            continue;
        }
        let input_bytes = frames as usize * s.blockalign;
        debug_assert!(input_bytes <= s.byte_scratch.len());
        // WASAPI QPC timestamp of the first frame, 100 ns units -> ns. Zero
        // means unavailable; fall back to the extrapolated timeline.
        let ts = if info.timestamp != 0 {
            info.timestamp.saturating_mul(100)
        } else {
            *next_ts
        };
        if anchor.is_none() {
            *anchor = Some((ts, Instant::now()));
        }
        // AUDCLNT_BUFFERFLAGS_SILENT: buffer content is undefined, treat as
        // zeros. Feed the converter zeros so its resampler state stays in sync.
        let data: &[u8] = if info.flags.silent {
            s.byte_scratch[..input_bytes].fill(0);
            &s.byte_scratch[..input_bytes]
        } else {
            &s.byte_scratch[..input_bytes]
        };
        let n_out = s.converter.convert(data, &mut s.out_scratch);
        if n_out > 0 {
            // Keep the emitted timeline monotonic even when silence
            // extrapolation ran slightly ahead of the real QPC stamp.
            let ts_emit = ts.max(*next_ts);
            on_pcm(&s.out_scratch[..n_out * 2], ts_emit);
            *next_ts = ts_emit.saturating_add(frame_dur_ns(n_out));
        }
    }
    true
}

/// Synthesize silence until the emitted timeline catches up with "now"
/// (anchored to the first real packet's QPC stamp), bounded per wakeup.
fn emit_silence<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    next_ts: &mut u64,
    anchor: &mut Option<(u64, Instant)>,
) {
    let Some((qpc_ns, at)) = *anchor else { return };
    let now = qpc_ns.saturating_add(u64::try_from(at.elapsed().as_nanos()).unwrap_or(u64::MAX));
    let chunk_ns = frame_dur_ns(s.silence.len() / 2);
    for _ in 0..MAX_SILENCE_CHUNKS_PER_WAKE {
        if next_ts.saturating_add(chunk_ns) > now {
            break;
        }
        on_pcm(&s.silence, *next_ts);
        *next_ts = next_ts.saturating_add(chunk_ns);
    }
}
