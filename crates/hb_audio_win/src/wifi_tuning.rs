//! Session-scoped Wi-Fi background-scan suppression (Windows).
//!
//! Field pain point (docs/latency-budget.md「链路停顿的处置口径」): on 5 GHz Wi-Fi
//! the link stalls 0.4–0.8 s every 20–40 s. Research points at the *client's*
//! background off-channel scan (50–500 ms dwell per channel, same periodicity)
//! rather than AP buffering (A-MPDU aggregation is milliseconds). This module
//! turns the per-interface `wlan_intf_opcode_background_scan_enabled` opcode
//! off while a HarmonicBus session runs and restores the previous value on
//! drop — the software adapts to the link, the user changes nothing
//! (docs/latency-budget.md design principle).
//!
//! Known boundary: if the process dies without dropping the guard, the setting
//! persists until the next session or a reboot; documented in user-guide §7.
//! This module owns every unsafe call; callers only see the safe guard type.

/// Result of [`engage_wifi_scan_guard`].
pub enum WifiScanGuardOutcome {
    /// Suppression active; dropping the guard restores the previous state.
    Engaged(WifiScanGuard),
    /// No WLAN interfaces usable (Ethernet desktop, VM, service off) — the
    /// normal case for wired machines; nothing was changed.
    NoWifi,
    /// WLAN API reachable but suppression could not be applied; message is
    /// for diagnostics. Best-effort by contract: callers log at most.
    Failed(String),
}

/// Engage background-scan suppression on every WLAN interface. Best-effort
/// and session-scoped: hold the guard for the session lifetime.
pub fn engage_wifi_scan_guard() -> WifiScanGuardOutcome {
    #[cfg(windows)]
    {
        match imp::engage() {
            Ok(Some(restores)) => WifiScanGuardOutcome::Engaged(WifiScanGuard {
                inner: Some(restores),
            }),
            Ok(None) => WifiScanGuardOutcome::NoWifi,
            Err(msg) => WifiScanGuardOutcome::Failed(msg),
        }
    }
    #[cfg(not(windows))]
    {
        WifiScanGuardOutcome::NoWifi
    }
}

/// RAII guard: dropping it restores the saved background-scan state.
pub struct WifiScanGuard {
    #[cfg(windows)]
    inner: Option<imp::GuardState>,
}

// GuardState 内含 wlanapi 的 `HANDLE`（*mut c_void）：该句柄不是线程仿射
// 资源（与 COM STA 单元不同），wlanapi 的 query/set 可从任意线程调用，
// 跨线程移动它安全。SenderCore 持有本 guard，而 SenderCore 必须满足 Send
// （hb_bridge 的会话注册表是跨线程静态量）。
#[cfg(windows)]
unsafe impl Send for WifiScanGuard {}

impl WifiScanGuard {
    /// Restore now instead of at drop. Idempotent.
    pub fn release(&mut self) {
        #[cfg(windows)]
        {
            self.inner = None;
        }
    }
}

#[cfg(windows)]
mod imp {
    use std::ffi::c_void;

    use windows_sys::Win32::Foundation::HANDLE;
    use windows_sys::Win32::NetworkManagement::WiFi::{
        WLAN_API_VERSION_2_0, WLAN_INTERFACE_INFO_LIST, WLAN_OPCODE_VALUE_TYPE, WlanCloseHandle,
        WlanEnumInterfaces, WlanFreeMemory, WlanOpenHandle, WlanQueryInterface, WlanSetInterface,
        wlan_intf_opcode_background_scan_enabled, wlan_opcode_value_type_query_only,
    };
    use windows_sys::core::GUID;

    const ERROR_SUCCESS: u32 = 0;

    /// Per-interface saved value: restore on drop.
    pub struct GuardState {
        client: HANDLE,
        /// (interface GUID, previous opcode value) pairs, in query order.
        restores: Vec<(GUID, u32)>,
    }

    /// None = nothing applicable (no WLAN). Err = WLAN present but every
    /// interface resisted the change.
    pub fn engage() -> Result<Option<GuardState>, String> {
        let mut negotiated: u32 = 0;
        let mut client: HANDLE = std::ptr::null_mut();
        let rc = unsafe {
            WlanOpenHandle(
                WLAN_API_VERSION_2_0,
                std::ptr::null(),
                &mut negotiated,
                &mut client,
            )
        };
        if rc != ERROR_SUCCESS {
            // WLAN AutoConfig service off or no WLAN support: not applicable.
            return Ok(None);
        }
        let mut list: *mut WLAN_INTERFACE_INFO_LIST = std::ptr::null_mut();
        let rc = unsafe { WlanEnumInterfaces(client, std::ptr::null(), &mut list) };
        if rc != ERROR_SUCCESS || list.is_null() {
            unsafe { WlanCloseHandle(client, std::ptr::null()) };
            return Ok(None);
        }
        let count = unsafe { (*list).dwNumberOfItems } as usize;
        let mut restores = Vec::new();
        let mut last_fail: Option<u32> = None;
        for i in 0..count {
            // WLAN_INTERFACE_INFO_LIST.InterfaceInfo is a length-1 tail array;
            // the real length is dwNumberOfItems.
            let item = unsafe { (*list).InterfaceInfo.as_ptr().add(i) };
            let guid = unsafe { (*item).InterfaceGuid };
            // Read the current value so drop can restore it verbatim.
            let mut size: u32 = 0;
            let mut data: *mut c_void = std::ptr::null_mut();
            let mut vt: WLAN_OPCODE_VALUE_TYPE = 0;
            let rc = unsafe {
                WlanQueryInterface(
                    client,
                    &guid,
                    wlan_intf_opcode_background_scan_enabled,
                    std::ptr::null(),
                    &mut size,
                    &mut data,
                    &mut vt,
                )
            };
            if rc != ERROR_SUCCESS || data.is_null() || size < 4 {
                last_fail = Some(rc);
                continue;
            }
            let prev = unsafe { *(data as *const u32) };
            unsafe { WlanFreeMemory(data) };
            // query_only values are policy-managed; setting them is refused.
            if vt == wlan_opcode_value_type_query_only {
                last_fail = Some(rc);
                continue;
            }
            const FALSE: u32 = 0;
            let rc = unsafe {
                WlanSetInterface(
                    client,
                    &guid,
                    wlan_intf_opcode_background_scan_enabled,
                    4,
                    &FALSE as *const u32 as *const c_void,
                    std::ptr::null(),
                )
            };
            if rc != ERROR_SUCCESS {
                last_fail = Some(rc);
                continue;
            }
            restores.push((guid, prev));
        }
        unsafe { WlanFreeMemory(list as *mut c_void) };
        if restores.is_empty() {
            unsafe { WlanCloseHandle(client, std::ptr::null()) };
            return match last_fail {
                Some(rc) => Err(format!("wlanapi set background-scan failed, rc={rc}")),
                None => Ok(None),
            };
        }
        Ok(Some(GuardState { client, restores }))
    }

    impl Drop for GuardState {
        fn drop(&mut self) {
            for (guid, prev) in &self.restores {
                unsafe {
                    WlanSetInterface(
                        self.client,
                        guid,
                        wlan_intf_opcode_background_scan_enabled,
                        4,
                        prev as *const u32 as *const c_void,
                        std::ptr::null(),
                    );
                }
            }
            unsafe { WlanCloseHandle(self.client, std::ptr::null()) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Best-effort by contract: engaging must never panic, whatever the host
    /// machine is (with/without Wi-Fi, service on/off).
    #[test]
    fn engage_never_panics() {
        let outcome = engage_wifi_scan_guard();
        // On a Wi-Fi machine this engages and the guard restores on drop;
        // anywhere else it is NoWifi/Failed — all valid, none may panic.
        if let WifiScanGuardOutcome::Engaged(mut guard) = outcome {
            guard.release();
        }
    }
}
