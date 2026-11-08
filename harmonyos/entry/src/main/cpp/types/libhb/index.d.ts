// Type declarations for the hb_bridge NAPI module (libhb.so).
//
// The C++ shim (napi_init.cpp) forwards each function to the flat C ABI in
// crates/hb_bridge/src/ohos_api.rs. All strings are UTF-8; every string
// returned here is already copied into a JS string and the underlying C
// allocation freed, so callers never manage native memory.

export const hbReceiverStart: (name: string, jitterMs: number, group: string, password: string) => bigint;
export const hbReceiverStop: (handle: bigint) => void;
export const hbReceiverSnapshot: (handle: bigint) => string;
export const hbReceiverSetGain: (handle: bigint, streamId: number, gainDb: number) => void;
export const hbReceiverSetMute: (handle: bigint, streamId: number, muted: boolean) => void;
export const hbReceiverSenders: (handle: bigint) => string;
export const hbReceiverSetAdmission: (handle: bigint, acceptAll: boolean, namesJson: string, inviteJson: string) => void;
export const hbReceiverSourceHosts: (handle: bigint) => string;

export const hbSenderStart: (peer: string, name: string, group: string, password: string) => bigint;
export const hbPresenceStart: (name: string, group: string) => void;
export const hbPresenceStop: () => void;
export const hbPresenceWanted: () => string;
export const hbSenderStop: (handle: bigint) => void;
export const hbSenderSnapshot: (handle: bigint) => string;

export const hbDiscoveryStart: (group: string) => bigint;
export const hbDiscoveryStop: (handle: bigint) => void;
export const hbDiscoverySnapshot: (handle: bigint) => string;

export const hbDiagnostics: () => string;
export const hbLastError: () => string;
export const hbLinkScore: (rttMs: number, jitterMs: number, lossPct: number) => number;

// PCM seam: the ArkTS capture host attaches the ring, pushes interleaved
// stereo f32 at 48 kHz with a monotonic timestamp (ns), then detaches.
export const hbAttachFeed: () => bigint;
export const hbPushPcm: (handle: bigint, samples: Float32Array, frames: number, tsNs: number) => boolean;
export const hbDetachFeed: (handle: bigint) => void;
export const hbSenderActive: () => boolean;
export const hbRequestStopSession: () => void;

// System-audio capture (AVScreenCapture, implemented in capture.cpp).
// Start triggers the system consent dialog and requires a live sender
// session (the capture feeds that session's PCM ring).
export const hbCaptureStart: () => boolean;
export const hbCaptureStop: () => void;
export const hbCaptureStats: () => string;
