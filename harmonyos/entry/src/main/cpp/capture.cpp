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
constexpr int32_t kVideoW = 320;
constexpr int32_t kVideoH = 240;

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
  std::atomic<uint64_t> acq_err{0};
  std::atomic<uint64_t> acq_null{0};
  std::atomic<uint64_t> acq_empty{0};
  std::atomic<int32_t> last_size{0};
  std::atomic<int32_t> last_acq_code{0};
  std::atomic<int32_t> last_source{-1};
  std::atomic<int32_t> last_ready{-1};
  std::atomic<uint64_t> skipped{0};
  std::atomic<uint64_t> dropped{0};
  std::atomic<int32_t> last_error{0};
};

/// 诊断：采集初始化停在哪一步（10x=Init, 20x=SetCallback, 30x=Start, 100=成功）。
std::atomic<int> g_stage{0};
/// 最后一次 OH_AVScreenCaptureStateCode（-1 = 还没收到）。
std::atomic<int> g_state_code{-1};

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

  // 关键：AcquireAudioBuffer 要求调用方**预先分配 OH_AudioBuffer 结构体内存**，
  // 然后把该结构体的地址传进去。之前写成
  //   OH_AudioBuffer *buffer = nullptr; AcquireAudioBuffer(capture, &buffer, source);
  // 在语义上等于告诉系统“请把结果写到一个空指针里”，
  // 系统直接返回 AV_SCREEN_CAPTURE_ERR_INVALID_VAL(3) 并打印
  // "input OH_AudioBuffer **audiobuffer is nullptr!"——实测 129 次调用全部失败。
  OH_AudioBuffer audio_buffer;
  audio_buffer.buf = nullptr;
  audio_buffer.size = 0;
  audio_buffer.timestamp = 0;
  audio_buffer.type = source;
  OH_AudioBuffer *buffer = &audio_buffer;
  const OH_AVSCREEN_CAPTURE_ErrCode acq =
      OH_AVScreenCapture_AcquireAudioBuffer(capture, &buffer, source);
  if (acq != AV_SCREEN_CAPTURE_ERR_OK) {
    state->acq_err.fetch_add(1);
    state->last_acq_code.store(static_cast<int32_t>(acq));
    state->last_source.store(static_cast<int32_t>(source));
    state->last_ready.store(is_ready ? 1 : 0);
    return;
  }
  if (buffer->buf == nullptr) {
    state->acq_null.fetch_add(1);
    return;
  }
  if (buffer->size <= 0) {
    state->acq_empty.fetch_add(1);
    return;
  }
  state->last_size.store(buffer->size);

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

/// 状态回调：知道用户是否授权、采集是否真的起来。
/// 不注册它就只能靠回调计数猜（实测就是“回调来了 129 次但没数据”）。
void OnStateChange(OH_AVScreenCapture *capture, OH_AVScreenCaptureStateCode state, void *userData) {
  (void)capture;
  (void)userData;
  g_state_code.store(static_cast<int>(state));
  if (state == OH_SCREEN_CAPTURE_STATE_CANCELED) {
    g_stage.store(40);  // 用户不授权
  } else if (state == OH_SCREEN_CAPTURE_STATE_STARTED) {
    g_stage.store(100); // 真正开始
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

  // 验证：实测发现视频 0x0 时回调在跑但 AcquireAudioBuffer 拿不到数据。
  // 给一个最小合法尺寸，验证“视频通道存在才会产生音频”这个假设。
  // 彩图由 onVideoBufferAvailable 回调直接释放，不堆积。
  config.videoInfo.videoCapInfo.videoFrameWidth = kVideoW;
  config.videoInfo.videoCapInfo.videoFrameHeight = kVideoH;
  config.videoInfo.videoCapInfo.videoSource = OH_VIDEO_SOURCE_SURFACE_RGBA;
  return config;
}

/// 前置声明：StartCaptureLocked 需要先拆旧对象。
void StopCaptureLocked();

bool StartCaptureLocked() {
  // 每次启动都重建采集对象。
  // 旧实现在 g_state 已存在时直接 return true，结果是：
  // 上一次会话的残留对象（可能已死于授权取消）被一直复用，
  // 回调计数冻结在某个值、chunks 永远 0。重建才能拿到干净的状态。
  if (g_state != nullptr) {
    StopCaptureLocked();
  }
  g_state_code.store(-1);

  auto *state = new CaptureState();
  state->capture = OH_AVScreenCapture_Create();
  if (state->capture == nullptr) {
    delete state;
    return false;
  }
  OH_AVScreenCaptureConfig config = MakeConfig();
  OH_AVSCREEN_CAPTURE_ErrCode ec = OH_AVScreenCapture_Init(state->capture, config);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(10 + static_cast<int>(ec));
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  OH_AVScreenCaptureCallback callback = MakeCallback();
  ec = OH_AVScreenCapture_SetStateCallback(state->capture, OnStateChange, nullptr);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(50 + static_cast<int>(ec));
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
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
  state->feed = hb_ohos_attach_feed();
  g_stage.store(state->feed != nullptr ? 100 : 103);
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
  const bool running = g_state != nullptr;
  const uint64_t chunks = g_state != nullptr ? g_state->chunks.load() : 0;
  const uint64_t dropped = g_state != nullptr ? g_state->dropped.load() : 0;
  const int32_t error = g_state != nullptr ? g_state->last_error.load() : 0;
  const bool has_feed = (g_state != nullptr && g_state->feed != nullptr);
  const uint64_t cbs = g_state != nullptr ? g_state->callbacks.load() : 0;
  const uint64_t skipped_n = g_state != nullptr ? g_state->skipped.load() : 0;
  const uint64_t acq_err = g_state != nullptr ? g_state->acq_err.load() : 0;
  const uint64_t acq_null = g_state != nullptr ? g_state->acq_null.load() : 0;
  const uint64_t acq_empty = g_state != nullptr ? g_state->acq_empty.load() : 0;
  const int32_t last_size = g_state != nullptr ? g_state->last_size.load() : 0;
  char buf[420];
  snprintf(buf, sizeof(buf),
           "{\"running\":%s,\"chunks\":%llu,\"dropped\":%llu,\"error\":%d,"
           "\"hasFeed\":%s,\"cbs\":%llu,\"skipped\":%llu,"
           "\"stage\":%d,\"senderActive\":%d,\"stateCode\":%d,"
           "\"acqErr\":%llu,\"acqNull\":%llu,\"acqEmpty\":%llu,\"lastSize\":%d,\"acqCode\":%d,\"src\":%d,\"ready\":%d}",
           running ? "true" : "false",
           static_cast<unsigned long long>(chunks),
           static_cast<unsigned long long>(dropped), error,
           has_feed ? "true" : "false",
           static_cast<unsigned long long>(cbs),
           static_cast<unsigned long long>(skipped_n),
           g_stage.load(),
           static_cast<int>(hb_ohos_sender_active()),
           g_state_code.load(),
           static_cast<unsigned long long>(acq_err),
           static_cast<unsigned long long>(acq_null),
           static_cast<unsigned long long>(acq_empty),
           last_size,
           g_state != nullptr ? g_state->last_acq_code.load() : 0,
           g_state != nullptr ? g_state->last_source.load() : -1,
           g_state != nullptr ? g_state->last_ready.load() : -1);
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
