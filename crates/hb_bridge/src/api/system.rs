//! Platform hints for the UI. No session state; safe to call at any time.

/// Whether the current default render device looks like a Bluetooth output.
///
/// Windows enumerates the default render endpoint and matches its friendly
/// name against known Bluetooth markers (`Bluetooth`, `蓝牙`, `Hands-Free`,
/// `A2DP`, `AirPods`). Name matching is best effort — a manually renamed
/// endpoint can hide the marker — but it is exactly the signal the UI needs
/// for the Bluetooth latency warning in docs/latency-budget.md.
///
/// Android and other non-Windows targets return `false`: there is no WASAPI
/// render endpoint there, and the Android receiver uses the platform playback
/// backend instead of a Windows default device.
pub fn default_output_is_bluetooth() -> bool {
    #[cfg(windows)]
    {
        default_output_is_bluetooth_windows()
    }
    #[cfg(not(windows))]
    {
        false
    }
}

/// Render (playback) endpoints to choose from, as friendly names. The UI's
/// device dropdown adds an implicit "default device" entry; these are the
/// explicit ones.
///
/// Windows: WASAPI render endpoint enumeration, run on a short-lived thread
/// (same STA-safety policy as the Bluetooth probe). Other targets return an
/// empty list — Android/HarmonyOS hand audio to the system output and an app
/// cannot pick an endpoint. Enumeration failure is an error, not an empty
/// list, so the UI can explain instead of showing a blank dropdown.
#[flutter_rust_bridge::frb(sync)]
pub fn list_audio_devices() -> Result<Vec<String>, String> {
    #[cfg(windows)]
    {
        hb_audio_win::list_capture_devices().map_err(|e| e.to_string())
    }
    #[cfg(not(windows))]
    {
        Ok(Vec::new())
    }
}

#[cfg(windows)]
fn default_output_is_bluetooth_windows() -> bool {
    // Enumerate on a short-lived thread, exactly like
    // `hb_audio_win::list_capture_devices`: `CoInitializeEx(MTA)` fails with
    // RPC_E_CHANGED_MODE on a thread already living in an STA (the Flutter
    // Windows runner thread is one), which would silently turn every probe
    // into `false`. A fresh thread also keeps the potentially slow
    // enumeration off the caller's thread.
    let (tx, rx) = std::sync::mpsc::channel();
    let spawned = std::thread::Builder::new()
        .name("hb-bluetooth-probe".into())
        .spawn(move || {
            let _ = tx.send(probe_default_render_name());
        });
    if spawned.is_err() {
        return false; // advisory hint: degrade, never fail the caller
    }
    match rx.recv() {
        Ok(Some(name)) => name_is_bluetooth(&name),
        _ => false,
    }
}

/// Friendly name of the default render endpoint; `None` when enumeration
/// fails (no device, COM unavailable). Both degrade to "not Bluetooth".
#[cfg(windows)]
fn probe_default_render_name() -> Option<String> {
    if wasapi::initialize_mta().is_err() {
        return None;
    }
    let enumerator = wasapi::DeviceEnumerator::new().ok()?;
    let device = enumerator
        .get_default_device(&wasapi::Direction::Render)
        .ok()?;
    device.get_friendlyname().ok()
}

#[cfg_attr(not(windows), allow(dead_code))]
fn name_is_bluetooth(name: &str) -> bool {
    let lower = name.to_lowercase();
    ["bluetooth", "蓝牙", "hands-free", "a2dp", "airpods"]
        .iter()
        .any(|marker| lower.contains(marker))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bluetooth_name_markers() {
        assert!(name_is_bluetooth("Bluetooth Speaker"));
        assert!(name_is_bluetooth("耳机 (Bluetooth Hands-Free AG Audio)"));
        assert!(name_is_bluetooth("蓝牙耳机"));
        assert!(name_is_bluetooth("AirPods Pro"));
        assert!(name_is_bluetooth("WH-1000XM4 (A2DP)"));
        assert!(!name_is_bluetooth("Speakers (Realtek(R) Audio)"));
        assert!(!name_is_bluetooth("Headphones (2- USB Audio Device)"));
        assert!(!name_is_bluetooth("HDMI Output"));
    }

    #[test]
    fn default_output_probe_never_panics() {
        // Result depends on the machine; only the error-free shape is asserted.
        let _ = default_output_is_bluetooth();
    }

    /// The Flutter Windows runner calls the probe from its own thread; COM
    /// must not be required there. Repeated calls from a thread that already
    /// exists (any apartment) must return without panicking.
    #[test]
    fn probe_is_safe_from_a_reused_caller_thread() {
        for _ in 0..3 {
            let _ = default_output_is_bluetooth();
        }
    }
}
