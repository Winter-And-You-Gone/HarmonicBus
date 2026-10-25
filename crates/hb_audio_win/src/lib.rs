//! WASAPI 采集/播放（Windows）。
//! 契约：docs/architecture.md §关键设计决策 3；实质实现由第 1 期 Agent A 完成。
//! 回调纪律：on_pcm / pull 在 WASAPI 回调线程执行，内部禁止分配/加锁/syscall。

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioError {
    NotImplemented,
}

impl std::fmt::Display for AudioError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AudioError::NotImplemented => write!(f, "phase1-A 未实现"),
        }
    }
}

impl std::error::Error for AudioError {}

/// 采集句柄，drop 即停止采集。
pub struct CaptureHandle {
    _private: (),
}

/// 播放句柄，drop 即停止播放。
pub struct OutputHandle {
    _private: (),
}

/// 打开默认输出设备的 loopback 采集（整机系统声音）。
/// on_pcm(interleaved f32 48k 立体声, 单调钟 ns)。TODO(phase1-A)
pub fn start_loopback_capture(
    _device: Option<&str>,
    _on_pcm: impl FnMut(&[f32], u64) + Send + 'static,
) -> Result<CaptureHandle, AudioError> {
    Err(AudioError::NotImplemented)
}

/// 打开默认输出（共享模式、IAudioClient3 小周期），每周期调用 pull 填充缓冲。TODO(phase1-A)
pub fn open_default_output(
    _pull: impl Fn(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    Err(AudioError::NotImplemented)
}

/// 枚举可采集的渲染设备名。TODO(phase1-A)
pub fn list_capture_devices() -> Result<Vec<String>, AudioError> {
    Err(AudioError::NotImplemented)
}
