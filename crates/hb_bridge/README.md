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
