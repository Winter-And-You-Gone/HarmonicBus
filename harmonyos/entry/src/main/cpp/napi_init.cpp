// NAPI shim for the HarmonicBus native core.
//
// The Rust library (libhb_bridge.so) exposes a flat C ABI
// (crates/hb_bridge/src/ohos_api.rs). ArkTS cannot load that directly: it
// loads NAPI modules registered by name. This file registers a module
// `hb_napi` whose functions forward 1:1 to the C ABI, converting
// napi_value <-> C types and freeing every C string it copies out.
//
// Why the shim lives here rather than in Rust: the ArkTS build already
// compiles this C++ file (the module name and property table are build
// configuration), and it keeps the Rust crate free of N-API headers while
// still producing one .so the HAP can load.
//
// Threading: every function is called from the ArkTS UI or capture thread.
// `PushPcm` is the only hot path; it copies into the Rust SPSC ring and must
// not allocate on the JS side beyond the buffer it already owns.

#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include "napi/native_api.h"

// ---- Rust C ABI (crates/hb_bridge/src/ohos_api.rs + session/ohos_feed.rs) --
extern "C" {
char *hb_receiver_start(const char *name, float jitter_ms, const char *group, const char *password);
void hb_receiver_stop(char *handle);
char *hb_receiver_snapshot(char *handle);
void hb_receiver_set_gain(char *handle, uint32_t stream_id, float gain_db);
void hb_receiver_set_mute(char *handle, uint32_t stream_id, int32_t muted);
char *hb_receiver_senders(char *handle);
void hb_receiver_set_admission(char *handle, int32_t accept_all, const char *names_json, const char *invite_json);
char *hb_receiver_source_hosts(char *handle);

char *hb_sender_start(const char *peer, const char *name, const char *group, const char *password);
void hb_presence_start(const char *name, const char *group);
void hb_presence_stop();
char *hb_presence_wanted();
void hb_sender_stop(char *handle);
char *hb_sender_snapshot(char *handle);

void *hb_discovery_start(const char *group);
void hb_discovery_stop(void *session);
char *hb_discovery_snapshot(void *session);

char *hb_diagnostics();
char *hb_last_error();
int32_t hb_link_score(float rtt_ms, float jitter_ms, float loss_pct);
void hb_free_string(char *s);

void *hb_ohos_attach_feed();
int32_t hb_ohos_push_pcm(void *handle, const float *samples, uint32_t frames, int64_t ts_ns);
void hb_ohos_detach_feed(void *handle);
int32_t hb_ohos_sender_active();
void hb_ohos_request_stop_session();
}

// Implemented in capture.cpp: system-audio capture (AVScreenCapture).
void RegisterCaptureFunctions(napi_env env, napi_value exports);

namespace {

/// Read a JS string argument as UTF-8 into `out`; returns false on failure.
bool GetString(napi_env env, napi_value value, std::string &out) {
  size_t len = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok) {
    return false;
  }
  out.resize(len);
  if (len == 0) {
    return true;
  }
  // napi_get_value_string_utf8 writes len bytes + NUL, so size must be len+1.
  std::vector<char> buf(len + 1);
  size_t copied = 0;
  if (napi_get_value_string_utf8(env, value, buf.data(), buf.size(), &copied) != napi_ok) {
    return false;
  }
  out.assign(buf.data(), copied);
  return true;
}

/// Copy a C string into a JS string and free the C allocation.
napi_value TakeString(napi_env env, char *cstr) {
  napi_value result;
  if (cstr == nullptr) {
    napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &result);
    return result;
  }
  napi_create_string_utf8(env, cstr, NAPI_AUTO_LENGTH, &result);
  hb_free_string(cstr);
  return result;
}

napi_value MakeBigInt(napi_env env, void *handle) {
  napi_value result;
  napi_create_bigint_uint64(env, reinterpret_cast<uint64_t>(handle), &result);
  return result;
}

void *FromBigInt(napi_env env, napi_value value) {
  uint64_t raw = 0;
  bool lossless = false;
  if (napi_get_value_bigint_uint64(env, value, &raw, &lossless) != napi_ok) {
    return nullptr;
  }
  return reinterpret_cast<void *>(raw);
}

// ---- Receiver -------------------------------------------------------------

napi_value ReceiverStart(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

  std::string name, group, password;
  double jitter = 40.0;
  if (argc < 4 || !GetString(env, argv[0], name) || !GetString(env, argv[2], group) ||
      !GetString(env, argv[3], password)) {
    napi_throw_type_error(env, nullptr, "hbReceiverStart(name, jitterMs, group, password)");
    return nullptr;
  }
  if (napi_get_value_double(env, argv[1], &jitter) != napi_ok) {
    napi_throw_type_error(env, nullptr, "hbReceiverStart(name, jitterMs, group, password)");
    return nullptr;
  }
  char *handle = hb_receiver_start(name.c_str(), static_cast<float>(jitter), group.c_str(), password.c_str());
  return MakeBigInt(env, handle);
}

napi_value ReceiverStop(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc >= 1) {
    hb_receiver_stop(reinterpret_cast<char *>(FromBigInt(env, argv[0])));
  }
  return nullptr;
}

napi_value ReceiverSnapshot(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  char *handle = argc >= 1 ? reinterpret_cast<char *>(FromBigInt(env, argv[0])) : nullptr;
  return TakeString(env, hb_receiver_snapshot(handle));
}

napi_value ReceiverSenders(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  char *handle = argc >= 1 ? reinterpret_cast<char *>(FromBigInt(env, argv[0])) : nullptr;
  return TakeString(env, hb_receiver_senders(handle));
}

napi_value ReceiverSetAdmission(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 4) return nullptr;
  bool accept_all = false;
  napi_get_value_bool(env, argv[1], &accept_all);
  std::string names;
  std::string invite;
  GetString(env, argv[2], names);
  GetString(env, argv[3], invite);
  hb_receiver_set_admission(reinterpret_cast<char *>(FromBigInt(env, argv[0])),
                            accept_all ? 1 : 0, names.c_str(), invite.c_str());
  return nullptr;
}

napi_value ReceiverSourceHosts(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  char *handle = argc >= 1 ? reinterpret_cast<char *>(FromBigInt(env, argv[0])) : nullptr;
  return TakeString(env, hb_receiver_source_hosts(handle));
}

napi_value ReceiverSetGain(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 3) return nullptr;
  uint32_t id = 0;
  double gain = 0.0;
  napi_get_value_uint32(env, argv[1], &id);
  napi_get_value_double(env, argv[2], &gain);
  hb_receiver_set_gain(reinterpret_cast<char *>(FromBigInt(env, argv[0])), id, static_cast<float>(gain));
  return nullptr;
}

napi_value ReceiverSetMute(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 3) return nullptr;
  uint32_t id = 0;
  bool muted = false;
  napi_get_value_uint32(env, argv[1], &id);
  napi_get_value_bool(env, argv[2], &muted);
  hb_receiver_set_mute(reinterpret_cast<char *>(FromBigInt(env, argv[0])), id, muted ? 1 : 0);
  return nullptr;
}

// ---- Sender ---------------------------------------------------------------

napi_value SenderStart(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  std::string peer, name, group, password;
  if (argc < 4 || !GetString(env, argv[0], peer) || !GetString(env, argv[1], name) ||
      !GetString(env, argv[2], group) || !GetString(env, argv[3], password)) {
    napi_throw_type_error(env, nullptr, "hbSenderStart(peer, name, group, password)");
    return nullptr;
  }
  char *handle = hb_sender_start(peer.c_str(), name.c_str(), group.c_str(), password.c_str());
  return MakeBigInt(env, handle);
}

napi_value SenderStop(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc >= 1) {
    hb_sender_stop(reinterpret_cast<char *>(FromBigInt(env, argv[0])));
  }
  return nullptr;
}

napi_value PresenceStart(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  std::string name, group;
  if (argc < 2 || !GetString(env, argv[0], name) || !GetString(env, argv[1], group)) {
    napi_throw_type_error(env, nullptr, "hbPresenceStart(name, group)");
    return nullptr;
  }
  hb_presence_start(name.c_str(), group.c_str());
  return nullptr;
}

napi_value PresenceStop(napi_env env, napi_callback_info info) {
  (void)env;
  (void)info;
  hb_presence_stop();
  return nullptr;
}

napi_value PresenceWanted(napi_env env, napi_callback_info info) {
  (void)info;
  return TakeString(env, hb_presence_wanted());
}

napi_value SenderSnapshot(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  char *handle = argc >= 1 ? reinterpret_cast<char *>(FromBigInt(env, argv[0])) : nullptr;
  return TakeString(env, hb_sender_snapshot(handle));
}

// ---- Discovery ------------------------------------------------------------

napi_value DiscoveryStart(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  std::string group;
  if (argc < 1 || !GetString(env, argv[0], group)) {
    napi_throw_type_error(env, nullptr, "hbDiscoveryStart(group)");
    return nullptr;
  }
  return MakeBigInt(env, hb_discovery_start(group.c_str()));
}

napi_value DiscoveryStop(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc >= 1) {
    hb_discovery_stop(FromBigInt(env, argv[0]));
  }
  return nullptr;
}

napi_value DiscoverySnapshot(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  void *session = argc >= 1 ? FromBigInt(env, argv[0]) : nullptr;
  return TakeString(env, hb_discovery_snapshot(session));
}

// ---- Diagnostics ----------------------------------------------------------

napi_value Diagnostics(napi_env env, napi_callback_info info) {
  (void)info;
  return TakeString(env, hb_diagnostics());
}

napi_value LastError(napi_env env, napi_callback_info info) {
  (void)info;
  return TakeString(env, hb_last_error());
}

// ---- PCM seam -------------------------------------------------------------

napi_value AttachFeed(napi_env env, napi_callback_info info) {
  (void)info;
  return MakeBigInt(env, hb_ohos_attach_feed());
}

/// `hbPushPcm(handle, samples: ArrayBuffer, frames, tsNs)`.
/// `samples` is a Float32 array view of interleaved stereo PCM. The copy into
/// the SPSC ring happens inside Rust; this shim only borrows the buffer.
napi_value PushPcm(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 4) return nullptr;
  void *handle = FromBigInt(env, argv[0]);
  void *data = nullptr;
  bool isTypedArray = false;
  if (napi_is_typedarray(env, argv[1], &isTypedArray) != napi_ok || !isTypedArray) {
    napi_throw_type_error(env, nullptr, "hbPushPcm expects a Float32Array");
    return nullptr;
  }
  napi_typedarray_type type;
  napi_value arraybuffer;
  size_t offset = 0;
  size_t element_count = 0;
  if (napi_get_typedarray_info(env, argv[1], &type, &element_count, &data, &arraybuffer, &offset) != napi_ok ||
      type != napi_float32_array) {
    napi_throw_type_error(env, nullptr, "hbPushPcm expects a Float32Array");
    return nullptr;
  }
  uint32_t frames = 0;
  int64_t ts_ns = 0;
  napi_get_value_uint32(env, argv[2], &frames);
  napi_get_value_int64(env, argv[3], &ts_ns);
  // Bounds are enforced here, not in Rust: hb_ohos_push_pcm trusts its C
  // caller (the native capture host), so a mismatched frames/buffer pair must
  // be rejected before it becomes an out-of-bounds read.
  if (static_cast<size_t>(frames) * 2 > element_count) {
    napi_throw_type_error(env, nullptr, "hbPushPcm: frames*2 exceeds the sample buffer");
    return nullptr;
  }
  int32_t ok = hb_ohos_push_pcm(handle, reinterpret_cast<const float *>(data), frames, ts_ns);
  napi_value result;
  napi_get_boolean(env, ok != 0, &result);
  return result;
}

napi_value DetachFeed(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc >= 1) {
    hb_ohos_detach_feed(FromBigInt(env, argv[0]));
  }
  return nullptr;
}

napi_value SenderActive(napi_env env, napi_callback_info info) {
  (void)info;
  napi_value result;
  napi_get_boolean(env, hb_ohos_sender_active() != 0, &result);
  return result;
}

napi_value RequestStopSession(napi_env env, napi_callback_info info) {
  (void)info;
  hb_ohos_request_stop_session();
  return nullptr;
}

/// `hbLinkScore(rttMs, jitterMs, lossPct)` → 0–100。纯函数，与 Flutter FFI
/// 共用同一份 Rust 实现，禁止在 ArkTS 里复写公式。
napi_value LinkScore(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  double rtt = 0.0;
  double jitter = 0.0;
  double loss = 0.0;
  if (argc >= 1) napi_get_value_double(env, argv[0], &rtt);
  if (argc >= 2) napi_get_value_double(env, argv[1], &jitter);
  if (argc >= 3) napi_get_value_double(env, argv[2], &loss);
  int32_t score = hb_link_score(static_cast<float>(rtt), static_cast<float>(jitter),
                                static_cast<float>(loss));
  napi_value result;
  napi_create_int32(env, score, &result);
  return result;
}

/// Module registration. `napi_module_register` is called by the loader with
/// this descriptor; the module name matches `library` in module.json5/CMake.
napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"hbReceiverStart", nullptr, ReceiverStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverStop", nullptr, ReceiverStop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverSnapshot", nullptr, ReceiverSnapshot, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverSetGain", nullptr, ReceiverSetGain, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverSetMute", nullptr, ReceiverSetMute, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverSenders", nullptr, ReceiverSenders, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverSetAdmission", nullptr, ReceiverSetAdmission, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbReceiverSourceHosts", nullptr, ReceiverSourceHosts, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbSenderStart", nullptr, SenderStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbSenderStop", nullptr, SenderStop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbSenderSnapshot", nullptr, SenderSnapshot, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbPresenceStart", nullptr, PresenceStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbPresenceStop", nullptr, PresenceStop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbPresenceWanted", nullptr, PresenceWanted, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbDiscoveryStart", nullptr, DiscoveryStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbDiscoveryStop", nullptr, DiscoveryStop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbDiscoverySnapshot", nullptr, DiscoverySnapshot, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbDiagnostics", nullptr, Diagnostics, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbLastError", nullptr, LastError, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbLinkScore", nullptr, LinkScore, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbAttachFeed", nullptr, AttachFeed, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbPushPcm", nullptr, PushPcm, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbDetachFeed", nullptr, DetachFeed, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbSenderActive", nullptr, SenderActive, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbRequestStopSession", nullptr, RequestStopSession, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  RegisterCaptureFunctions(env, exports);
  return exports;
}

napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "hb",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

}  // namespace

extern "C" __attribute__((constructor)) void RegisterHBNapiModule() {
  napi_module_register(&g_module);
}
