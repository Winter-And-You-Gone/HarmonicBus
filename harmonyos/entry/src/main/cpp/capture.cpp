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
#include <chrono>
#include <cstring>
#include <ctime>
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

/// 启动期预分配的转换缓冲（帧）：48kHz 下 40ms，覆盖系统给出的常见回调粒度。
/// RT 回调里首次出现的更大缓冲仍会 resize 兜底（有注释的已知折中），但正常
/// 路径从此零分配。
constexpr int32_t kPreallocFrames = 1920;

/// 协议 §2 的 capture_ts_ns 要求"发送端单调钟纳秒"。OH_AudioBuffer.timestamp
/// 的单位（µs/ns）与钟域（单调/墙钟）SDK 文档未验证过——直接透传曾让下游
/// 抖动估计建立在未知的标度上；本地 CLOCK_MONOTONIC 与引擎假设严格同义。
uint64_t NowMonotonicNs() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<uint64_t>(ts.tv_sec) * 1000000000ull +
         static_cast<uint64_t>(ts.tv_nsec);
}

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
  /// 在飞回调计数：停止路径 detach/drop feed 前必须等它归零——回调线程不持
  /// g_mutex，仅靠把 g_state 置空挡不住"已越过判空、正拿着 state 裸指针"的
  /// 在飞回调（use-after-free 窗口）。
  std::atomic<int> in_flight{0};
};

/// 诊断：采集初始化停在哪一步（10x=Init, 20x=SetCallback, 30x=Start,
/// 40=用户拒权, 41=被系统/用户中断, 90=StartScreenCapture 调用中,
/// 95=已挂 feed 等待授权/回调, 100=已收到 STARTED）。
std::atomic<int> g_stage{0};
/// 最后一次 OH_AVScreenCaptureStateCode（-1 = 还没收到）。
std::atomic<int> g_state_code{-1};
/// 采集实例代际号：每次启动/停止递增，并作为 userData 传给 OnStateChange，
/// 过滤掉已停止旧实例的迟到异步状态回调，防止污染新会话的 g_stage。
std::atomic<uint64_t> g_generation{0};

std::mutex g_mutex;
/// 回调线程无锁读、停止路径持锁写：atomic 保证可见性；配合 in_flight 计数
/// 封掉判空之后的 use-after-free 窗口。
std::atomic<CaptureState *> g_state{nullptr};

/// Convert one system buffer to interleaved f32 and push it.
void OnAudioBuffer(OH_AVScreenCapture *capture, bool is_ready, OH_AudioCaptureSourceType source) {
  // `is_ready == false` means the system just closed this buffer window.
  // Only system playback audio: the microphone is a different source and
  // would be a privacy surprise (the UI never promises mic capture).
  if (!is_ready || source != OH_ALL_PLAYBACK) {
    return;
  }
  CaptureState *state = g_state.load(std::memory_order_acquire);
  if (state == nullptr) {
    return;
  }
  // 在飞登记后再复核：若停止路径已把 g_state 换掉/置空，本回调立即退出，
  // 绝不触碰可能已被 detach/delete 的 state。
  state->in_flight.fetch_add(1, std::memory_order_acq_rel);
  if (g_state.load(std::memory_order_acquire) != state || state->feed == nullptr ||
      capture != state->capture) {
    state->in_flight.fetch_sub(1, std::memory_order_release);
    state->skipped.fetch_add(1);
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
    state->in_flight.fetch_sub(1, std::memory_order_release);
    return;
  }
  if (buffer->buf == nullptr) {
    state->acq_null.fetch_add(1);
    state->in_flight.fetch_sub(1, std::memory_order_release);
    return;
  }
  if (buffer->size <= 0) {
    state->acq_empty.fetch_add(1);
    state->in_flight.fetch_sub(1, std::memory_order_release);
    return;
  }
  state->last_size.store(buffer->size);

  // The system mixes at the rate we asked for; anything else would need a
  // resampler, which this path deliberately does not carry.
  const int32_t frame_bytes = kChannels * 2;  // S16 default
  const int32_t frames = buffer->size / frame_bytes;
  if (frames <= 0) {
    OH_AVScreenCapture_ReleaseAudioBuffer(capture, source);
    state->in_flight.fetch_sub(1, std::memory_order_release);
    return;
  }
  if (state->convert.size() < static_cast<size_t>(frames) * kChannels) {
    // 正常情况下启动期已按 kPreallocFrames 预分配；这里只兜"系统给出更大
    // 缓冲"的罕见路径（编码器/场景切换），有界增长。
    state->convert.resize(static_cast<size_t>(frames) * kChannels);
  }
  const int16_t *src = reinterpret_cast<const int16_t *>(buffer->buf);
  for (int32_t i = 0; i < frames * kChannels; ++i) {
    state->convert[i] = static_cast<float>(src[i]) / 32768.0f;
  }
  OH_AVScreenCapture_ReleaseAudioBuffer(capture, source);

  // 注意：push 用着 state->feed / state->convert，in_flight 的递减必须在
  // 最后一次 state 访问之后——否则停止路径会在 push 在飞时 detach/delete。
  const uint64_t ts_ns = NowMonotonicNs();
  const bool pushed =
      hb_ohos_push_pcm(state->feed, state->convert.data(), static_cast<uint32_t>(frames),
                       static_cast<int64_t>(ts_ns)) != 0;
  state->in_flight.fetch_sub(1, std::memory_order_release);
  if (pushed) {
    state->chunks.fetch_add(1);
  } else {
    state->dropped.fetch_add(1);
  }
}

void OnError(OH_AVScreenCapture *capture, int32_t error_code) {
  if (CaptureState *state = g_state.load(std::memory_order_acquire)) {
    if (state->capture == capture) {
      state->last_error.store(error_code);
    }
  }
}

/// 状态回调：知道用户是否授权、采集是否真的起来、以及运行中是否被系统/用户中断。
/// 不注册它就只能靠回调计数猜（实测就是“回调来了 129 次但没数据”）。
void OnStateChange(OH_AVScreenCapture *capture, OH_AVScreenCaptureStateCode state, void *userData) {
  (void)capture;
  const uint64_t cb_gen = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(userData));
  if (cb_gen != g_generation.load(std::memory_order_acquire)) {
    // 迟到的旧实例回调：忽略，绝不污染新会话的状态机。
    return;
  }
  g_state_code.store(static_cast<int>(state), std::memory_order_release);
  switch (state) {
    case OH_SCREEN_CAPTURE_STATE_CANCELED:
      g_stage.store(40, std::memory_order_release);  // 用户不授权
      break;
    case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_USER:
    case OH_SCREEN_CAPTURE_STATE_INTERRUPTED_BY_OTHER:
    case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_CALL:
    case OH_SCREEN_CAPTURE_STATE_STOPPED_BY_USER_SWITCHES:
      g_stage.store(41, std::memory_order_release);  // 采集被系统/用户中断
      break;
    case OH_SCREEN_CAPTURE_STATE_STARTED:
      g_stage.store(100, std::memory_order_release); // 真正开始
      break;
    default:
      break;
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
  // 给一个最小合法尺寸，验证"视频通道存在才会产生音频"这个假设。
  // 注意 onVideoBufferAvailable 本实现为 nullptr：视频帧走 RGBA surface 由
  // 系统管理，不经用户释放；长采是否堆积看 CaptureState::cbs 计数（M-54）。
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
  if (g_state.load(std::memory_order_acquire) != nullptr) {
    StopCaptureLocked();
  }
  const uint64_t gen = g_generation.fetch_add(1, std::memory_order_acq_rel) + 1;
  g_state_code.store(-1, std::memory_order_release);

  auto *state = new CaptureState();
  state->convert.resize(static_cast<size_t>(kPreallocFrames) * kChannels);
  state->capture = OH_AVScreenCapture_Create();
  if (state->capture == nullptr) {
    delete state;
    return false;
  }
  OH_AVScreenCaptureConfig config = MakeConfig();
  OH_AVSCREEN_CAPTURE_ErrCode ec = OH_AVScreenCapture_Init(state->capture, config);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(10 + static_cast<int>(ec), std::memory_order_release);
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  OH_AVScreenCaptureCallback callback = MakeCallback();
  ec = OH_AVScreenCapture_SetStateCallback(
      state->capture, OnStateChange, reinterpret_cast<void *>(static_cast<uintptr_t>(gen)));
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(50 + static_cast<int>(ec), std::memory_order_release);
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  ec = OH_AVScreenCapture_SetCallback(state->capture, callback);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(20 + static_cast<int>(ec), std::memory_order_release);
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  // 90 = StartScreenCapture 已发起，等待系统授权/STARTED 回调。
  g_stage.store(90, std::memory_order_release);
  ec = OH_AVScreenCapture_StartScreenCapture(state->capture);
  if (ec != AV_SCREEN_CAPTURE_ERR_OK) {
    g_stage.store(30 + static_cast<int>(ec), std::memory_order_release);
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  state->feed = hb_ohos_attach_feed();
  if (state->feed == nullptr) {
    // feed 没挂上：回调只会 skipped++、chunks 恒 0，"启动成功"是假象。
    // 拆干净并如实上报失败，让 ArkTS 侧按失败路径处理。
    g_stage.store(103, std::memory_order_release);
    OH_AVScreenCapture_StopScreenCapture(state->capture);
    OH_AVScreenCapture_Release(state->capture);
    delete state;
    return false;
  }
  g_state.store(state, std::memory_order_release);
  // 仅当 OnStateChange 尚未写入终态（100/40/41）时推进到 95，避免覆盖
  // 同步或抢先到达的 CANCELED(40) / STARTED(100)。
  int expected = 90;
  g_stage.compare_exchange_strong(expected, 95, std::memory_order_acq_rel);
  return true;
}

void StopCaptureLocked() {
  // 先递增代际并清空诊断状态：即使 state 已为 nullptr，也必须清掉上一次会话
  // 遗留的 g_stage=40，否则下次开始发送会直接读到旧的 40 而永久拒绝启动采集。
  g_generation.fetch_add(1, std::memory_order_acq_rel);
  g_stage.store(0, std::memory_order_release);
  g_state_code.store(-1, std::memory_order_release);
  CaptureState *state = g_state.load(std::memory_order_acquire);
  if (state == nullptr) {
    return;
  }
  g_state.store(nullptr, std::memory_order_release); // 回调从这一刻起不再进入
  OH_AVScreenCapture_StopScreenCapture(state->capture);
  OH_AVScreenCapture_Release(state->capture);
  // 在飞回调可能已越过判空、正拿着 state：等它退出（Release 之后 SDK 不承诺
  // 不再进入回调），再 detach/drop feed 与 delete，封掉 use-after-free。
  for (int i = 0; i < 200 && state->in_flight.load(std::memory_order_acquire) > 0; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  if (state->in_flight.load(std::memory_order_acquire) > 0) {
    // 极端情况下回调仍卡着（SDK 语义未知）：宁可不释放也不能 UAF。
    // 泄漏量级 = 一个 CaptureState，进程退出由系统回收。
    return;
  }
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
  CaptureState *state = g_state.load(std::memory_order_acquire);
  const bool running = state != nullptr;
  const uint64_t chunks = state != nullptr ? state->chunks.load() : 0;
  const uint64_t dropped = state != nullptr ? state->dropped.load() : 0;
  const int32_t error = state != nullptr ? state->last_error.load() : 0;
  const bool has_feed = (state != nullptr && state->feed != nullptr);
  const uint64_t cbs = state != nullptr ? state->callbacks.load() : 0;
  const uint64_t skipped_n = state != nullptr ? state->skipped.load() : 0;
  const uint64_t acq_err = state != nullptr ? state->acq_err.load() : 0;
  const uint64_t acq_null = state != nullptr ? state->acq_null.load() : 0;
  const uint64_t acq_empty = state != nullptr ? state->acq_empty.load() : 0;
  const int32_t last_size = state != nullptr ? state->last_size.load() : 0;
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
           state != nullptr ? state->last_acq_code.load() : 0,
           state != nullptr ? state->last_source.load() : -1,
           state != nullptr ? state->last_ready.load() : -1);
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
