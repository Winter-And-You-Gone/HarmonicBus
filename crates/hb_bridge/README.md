# hb_bridge

flutter_rust_bridge v2 session layer for the Flutter UI: `ReceiverSession`
and `SenderSession` wrap the same wiring as the command-line host
(`crates/hb_host` receiver.rs / sender.rs). Iron rule (docs/architecture.md):
audio data never crosses the FFI — the bridge carries control commands and
1 Hz statistics snapshots only.

## Layout

- `src/api/` — the bridged surface (codegen input). Thin wrappers only.
- `src/session/` — internal wiring (not bridged): receiver/sender session
  objects, RT-safe PCM ring, snapshot shared state. `SenderSession` in
  no-capture mode (`feed_pcm`) is the future Android JNI capture seam.
- `src/frb_generated.rs` — codegen output (do not edit).
- `flutter_rust_bridge.yaml` — codegen config (paths relative to repo root).

## Regenerating the FFI glue

Codegen CLI is pinned to the runtime crate version (`flutter_rust_bridge
= "=2.13.0"` in Cargo.toml). The CLI lives at `X:\frb\bin`
(`cargo install flutter_rust_bridge_codegen --root X:\frb --locked` to
reinstall). From the repository root:

```bash
export RUSTUP_HOME='X:\rustup' CARGO_HOME='X:\cargo'
export PATH="/x/cargo/bin:/x/frb/bin:$PATH"
flutter_rust_bridge_codegen generate --config-file crates/hb_bridge/flutter_rust_bridge.yaml
```

Generated Dart lands in `app/lib/src/bridge/gen/`; the app-side
`flutter_rust_bridge` dart dependency is added by the integration phase.

## Tests

`cargo test -p hb_bridge` runs the unit tests plus the end-to-end UDP
loopback test (`src/session/loopback.rs`): one process, receiver (synthetic
playback pull, no device) + sender (no capture, PCM fed in real time),
asserting the receiver snapshot shows the peer source with RTT > 0 and the
sender snapshot shows a connected session with RTT > 0.

## Android playback (第 5 期)

On `target_os = "android"` the receiver's `mix_into` pull runs on the Oboe
backend in `crates/hb_audio_android` (AAudio, OpenSL ES fallback): shared
low-latency output at HB_FORMAT, 5 ms callbacks, pre-zeroed buffer per the
`mix_into` contract. The Windows path still uses `hb_audio_win` (WASAPI);
the selection is a `cfg(target_os = "android")` switch in
`src/session/receiver.rs` with no behavior change on Windows.

## Android platform-supplied PCM seam (第 4 期)

On `target_os = "android"` the bridged `SenderSession::start` runs the
network/engine side only (`CaptureMode::None` — no WASAPI) and registers the
session in `src/session/android_feed.rs`, a small registry plus JNI exports
the Kotlin capture host calls directly (docs/ffi.md「Android JNI」; audio
never crosses Dart):

- `CaptureBridge.nativeSenderActive()` — session running flag (polled at
  150 ms by the authorization state machine);
- `CaptureBridge.nativeAttachFeed()` → raw handle / `nativeDetachFeed(handle)`
  — the feed-side `PcmRingTx` moves to Kotlin for the capture lifetime;
  detach is exactly-once, strictly after the reader thread joined;
- `CaptureBridge.nativePushPcm(handle, samples, tsNs)` — RT path from the
  AudioRecord reader thread (GetPrimitiveArrayCritical, no locks/allocs);
- `CaptureBridge.nativeRequestStopSession()` — full stop (bye) for the
  consent-denied / projection-revoked fallbacks.

The Kotlin side lives in `app/android/app/src/main/kotlin/dev/harmonicbus/
harmonic_bus/capture/` (authorization state machine, mediaProjection
foreground service, AudioRecord 48 kHz stereo float-with-16-bit-fallback,
WifiLock pairing) with JVM unit tests under `app/android/app/src/test/`.
The `jni = "0.21"` dependency is Android-target-only.
