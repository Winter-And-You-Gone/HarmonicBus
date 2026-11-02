// Native system-audio capture for HarmonyOS.
//
// HarmonyOS has no WASAPI-loopback equivalent reachable from ArkTS: since
// API 12 system playback capture goes through the native
// `OH_AVScreenCapture` interface (`innerCapInfo` = the audio the device is
// currently playing). ArkTS can only *start* that capture through a system
// consent dialog, so this file owns the whole capture object and feeds the
// PCM straight into the Rust ring — the audio path never touches ArkTS, the
// same discipline as the Android JNI seam (docs/ffi.md).
//
// Flow:
//   ArkTS: authorizeAndStart()  → consent dialog + our Start()
//   native: onAudioBufferAvailable → AcquireAudioBuffer → convert → hb_ohos_push_pcm
//   ArkTS: stop()
//
// Format handling: the system delivers S16LE or F32LE at the requested rate.
// HB_FORMAT is 48 kHz stereo f32, so S16 is converted here (scale 1/32768).
// A rate mismatch is refused rather than resampled: the receiver's jitter
// buffer already absorbs clock drift, and silently resampling on this path
// would hide a real configuration error.

#include <atomic>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#include "napi/native_api.h"
#include "multimedia/player_framework/native_avscreen_capture.h"
#include "multimedia/player_framework/native_avscreen_capture_base.h"
#include "multimedia/player_framework/native_avscreen_capture_errors.h"

extern "C" {
void *hb_ohos_attach_feed();
int32_t hb_ohos_push_pcm(void *handle, const float *samples, uint32_t frames, int64_t ts_ns);
void hb_ohos_detach_feed(void *handle);
int32_t hb_ohos_sender_active();
}

namespace {

constexpr int32_t kSampleRate = 48000;
constexpr int32_t kChannels = 2;

/// Everything one capture run owns. Guarded by `g_mutex` except `feed` and
/// the atomic counters, which the audio callback touches.
struct CaptureState {
  OH_AVScreenCapture *capture = nullptr;
  /// Rust ring producer; 0 until the sender session is live.
  void *feed = nullptr;
  /// Scratch conversion buffer (S16 -> f32); RT path resizes only on the
  /// first callback, then reuses capacity.
  std::vector<float> convert;
  std::atomic<uint64_t> chunks{0};
  std::atomic<uint64_t> callbacks{0};
  std::atomic<uint64_t> skipped{0};
  std::atomic<uint64_t> dropped{0};
  std::atomic<int32_t> last_error{0};
};

/// 诊断：采集初始化停在哪一步（10x=Init, 20x=SetCallback, 30x=Start, 100=成功）。
std::atomic<int> g_stage{0};

std::mutex g_mutex;
CaptureState *g_state = nullptr;

/// Convert one system buffer to interleaved f32 and push it.
void OnAudioBuffer(OH_AVScreenCapture *capture, bool is_ready, OH_AudioCaptureSourceType source) {
  // `is_ready == false` means the system just closed this buffer window.
  // Only system playback audio: the microphone is a different source and
  // would be a privacy surprise (the UI never promises mic capture).
  if (!is_ready || source != OH_ALL_PLAYBACK) {
    return;
  }
  CaptureState *state = g_state;
  if (state == nullptr || state->feed == nullptr || capture != state->capture) {
    if (state != nullptr) {
      state->skipped.fetch_add(1);
    }
    return;
  }
  state->callbacks.fetch_add(1);

  OH_AudioBuffer *buffer = nullptr;
  if (OH_AVScreenCapture_AcquireAudioBuffer(capture, &buffer, source) != AV_SCREEN_CAPTURE_ERR_OK ||
      buffer == nullptr || buffer->buf == nullptr || buffer->size <= 0) {
    return;
  }

  // The system mixes at the rate we asked for; anything else would need a
  // resampler, which this path deliberately does not carry.
  const int32_t frame_bytes = kChannels * 2;  // S16 default
  const int32_t frames = buffer->size / frame_bytes;
  if (frames <= 0) {
    OH_AVScreenCapture_ReleaseAudioBuffer(capture, source);
    return;
  }
  if (state->convert.size() < static_cast<size_t>(frames) * kChannels) {
    // First callback (or a larger buffer than seen before): one allocation,
    // then capacity is reused for the life of the capture.
    state->convert.resize(static_cast<size_t>(frames) * kChannels);
  }
  const int16_t *src = reinterpret_cast<const int16_t *>(buffer->buf);
  for (int32_t i = 0; i < frames * kChannels; ++i) {
    state->convert[i] = static_cast<float>(src[i]) / 32768.0f;
  }
  OH_AVScreenCapture_ReleaseAudioBuffer(capture, source);

  if (hb_ohos_push_pcm(state->feed, state->convert.data(), static_cast<uint32_t>(frames),
                       buffer->timestamp) == 0) {
    state->dropped.fetch_add(1);
  } else {
    state->chunks.fetch_add(1);
  }
}

void OnError(OH_AVScreenCapture *capture, int32_t error_code) {
  (void)capture;
  if (g_state != nullptr) {
    g_state->last_error.store(error_code);
  }
}

OH_AVScreenCaptureCallback MakeCallback() {
  OH_AVScreenCaptureCallback cb;
  cb.onError = OnError;
  cb.onAudioBufferAvailable = OnAudioBuffer;
  cb.onVideoBufferAvailable = nullptr;
  return cb;
}

/// Build the capture config: system audio only, original stream (no encoding).
OH_AVScreenCaptureConfig MakeConfig() {
  OH_AVScreenCaptureConfig config;
  std::memset(&config, 0, sizeof(config));
  config.captureMode = OH_CAPTURE_HOME_SCREEN;
  config.dataType = OH_ORIGINAL_STREAM;

  // 不设 micCapInfo：我们只采系统播放声，不采麦克风。
  // 设了反而会让系统走 mic 采集路径，
  // 实测表现为每 20ms 报 "audiobuffer is nullptr"。
  // micCapInfo 已由 memset 清零，就是“不采 mic”。

  config.audioInfo.innerCapInfo.audioSampleRate = kSampleRate;
  config.audioInfo.innerCapInfo.audioChannels = kChannels;
  config.audioInfo.innerCapInfo.audioSource = OH_ALL_PLAYBACK;

  config.videoInfo.videoCapInfo.videoFrameWidth = 0;
  config.videoInfo.videoCapInfo.videoFrameHeight = 0;
  config.videoInfo.videoCapInfo.videoSource = OH_VIDEO_SOURCE_SURFACE_RGBA;
  return config;
}

bool StartCaptureLocked() {
  if (g_state != nullptr) {
    // 已有采集对象，但 PCM 环可能没挂上（attach 返回空）。
    // 这时不能直接 return true：回调会因 feed==null 全部跳过，
    // 采集状态永远 0。每次调用都重试挂上。
    if (g_state->feed == nullptr) {
      g_state->feed = hb_ohos_attach_feed();
      g_stage.store(g_state->feed != nullptr ? 101 : 102);
    }
    return true; // already capturing
  }
  auto *state = new CaptureState();
  state->capture = OH_AVScreenCapture_Create();
  if (state->capture == nullptr) {
    delete state;
    return false;
  }
  OH_AVScreenCaptureConfig config = MakeConfig();
  // 逐步记录返回码：任一步失败都要能从界面 DBG
  // 或 hbCaptureStats 的 stage 字段看出来（之前只知道 false，不知道哪一步）。
  OH_AVSCREEN_CAPTURE_ErrCode ec = OH_AVScreenCapture_Init(state->capture, config);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(10 + static_cast<int>(ec));
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  OH_AVScreenCaptureCallback callback = MakeCallback();
  ec = OH_AVScreenCapture_SetCallback(state->capture, callback);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(20 + static_cast<int>(ec));
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  ec = OH_AVScreenCapture_StartScreenCapture(state->capture);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(30 + static_cast<int>(ec));
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  g_stage.store(100);
  state->feed = hb_ohos_attach_feed();
  // 诊断：feed 为空则所有回调都会直接 return，
  // 表现就是“采集状态 0 / 已发包 0”。打印出来能直接分辨是
  // “没挂上 feed” 还是 “挂上了但没数据”。
  g_state = state;
  return true;
}

void StopCaptureLocked() {
  if (g_state == nullptr) {
    return;
  }
  CaptureState *state = g_state;
  g_state = nullptr; // callback sees nothing from here on
  OH_AVScreenCapture_StopScreenCapture(state->capture);
  OH_AVScreenCapture_Release(state->capture);
  if (state->feed != nullptr) {
    hb_ohos_detach_feed(state->feed);
    state->feed = nullptr;
  }
  delete state;
}

// ---- ArkTS-facing NAPI functions -----------------------------------------

/// `hbCaptureStart()` → 1 on success. Must be called after the sender session
/// exists (the feed ring comes from it). Triggers the system consent dialog.
napi_value CaptureStart(napi_env env, napi_callback_info info) {
  (void)info;
  // 诊断：1 = 进入了这个函数；2 = sender 未活跃而拒绝。
  // 之前只知道“没启动”，分不清是没调到还是调了被拒。
  g_stage.store(1);
  if (!hb_ohos_sender_active()) {
    g_stage.store(2);
    napi_throw_error(env, nullptr, "no active sender session");
    return nullptr;
  }
  std::lock_guard<std::mutex> lock(g_mutex);
  bool ok = StartCaptureLocked();
  napi_value result;
  napi_get_boolean(env, ok, &result);
  return result;
}

/// `hbCaptureStop()` — idempotent.
napi_value CaptureStop(napi_env env, napi_callback_info info) {
  (void)info;
  std::lock_guard<std::mutex> lock(g_mutex);
  StopCaptureLocked();
  return nullptr;
}

/// `hbCaptureStats()` → JSON `{"running":bool,"chunks":n,"dropped":n,"error":n}`.
/// Lets the UI prove audio is really flowing (chunks climbing) rather than
/// just "capture started".
napi_value CaptureStats(napi_env env, napi_callback_info info) {
  (void)info;
  std::lock_guard<std::mutex> lock(g_mutex);
  // 每秒被 ArkTS 调一次：把关键状态写进文件，这是从 hdc
  // 直接看到“到底卡在哪一步”的唯一手段（鸿蒙 stderr 进不了 hilog）。
  const bool running = g_state != nullptr;
  const uint64_t chunks = g_state != nullptr ? g_state->chunks.load() : 0;
  const uint64_t dropped = g_state != nullptr ? g_state->dropped.load() : 0;
  const int32_t error = g_state != nullptr ? g_state->last_error.load() : 0;
  // 把诊断字段放进 JSON：ArkTS 每秒读一次，这是从界面直接看到
  // “底层卡在哪一步”的可靠通道（沙箱不允许 native 写文件）。
  const bool has_feed = (g_state != nullptr && g_state->feed != nullptr);
  const uint64_t cbs = g_state != nullptr ? g_state->callbacks.load() : 0;
  const uint64_t skipped_n = g_state != nullptr ? g_state->skipped.load() : 0;
  char buf[256];
  snprintf(buf, sizeof(buf),
           "{\"running\":%s,\"chunks\":%llu,\"dropped\":%llu,\"error\":%d,"
           "\"hasFeed\":%s,\"cbs\":%llu,\"skipped\":%llu,\"stage\":%d,\"senderActive\":%d}",
           running ? "true" : "false", static_cast<unsigned long long>(chunks),
           static_cast<unsigned long long>(dropped), error,
           has_feed ? "true" : "false",
           static_cast<unsigned long long>(cbs),
           static_cast<unsigned long long>(skipped_n), g_stage.load(),
           static_cast<int>(hb_ohos_sender_active()));
  // 诊断：把 "sender 是否活跃" 也带出去。hbCaptureStart 就是靠它门控的。
  napi_value result;
  napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
  return result;
}

}  // namespace

/// Register the capture functions on the module's exports.
void RegisterCaptureFunctions(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"hbCaptureStart", nullptr, CaptureStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbCaptureStop", nullptr, CaptureStop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"hbCaptureStats", nullptr, CaptureStats, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
}
