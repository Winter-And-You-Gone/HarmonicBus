import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android 平台通道（与 Kotlin 侧约定：通道名 `xyz.haoea.harmonicbus/platform`，
/// 方法 `setMulticastLock`，位置参数 bool）。
///
/// 只负责按契约调用；引用计数在 Kotlin 侧维护。Dart 侧另有独立布尔状态
/// 保证 acquire/release 严格配对，避免重复 acquire 泄漏引用计数。
const MethodChannel platformChannel = MethodChannel(
  'xyz.haoea.harmonicbus/platform',
);

/// 申请/释放 Android WifiManager.MulticastLock。
///
/// 非 Android 平台直接返回；任何异常都吞掉——mDNS 发现或播放不应因为拿不到
/// 多播锁而崩溃（部分网络/系统版本下即使无锁也能收到组播）。
Future<void> setMulticastLock({required bool enabled}) async {
  if (!Platform.isAndroid) return;
  try {
    await platformChannel.invokeMethod<void>('setMulticastLock', enabled);
  } on Object catch (error) {
    debugPrint('platform_channel: setMulticastLock($enabled) failed: $error');
  }
}

/// Android 侧诊断块（采集授权状态/通知权限/多播锁/接收保活服务）。
/// 非 Android 或通道异常时返回空串——诊断面板只显示 Rust 部分。
Future<String> platformDiagnostics() async {
  if (!Platform.isAndroid) return '';
  try {
    return await platformChannel.invokeMethod<String>('diagnostics') ?? '';
  } on Object catch (error) {
    debugPrint('platform_channel: diagnostics failed: $error');
    return '';
  }
}

/// 通知 Kotlin 采集会话已开始/已停止（权威触发，轮询只是兜底）。
/// 非 Android 无操作；异常吞掉，避免影响发送主流程。
Future<void> setSenderActive({required bool active}) async {
  if (!Platform.isAndroid) return;
  try {
    await platformChannel.invokeMethod<void>('senderActive', active);
  } on Object catch (error) {
    debugPrint('platform_channel: senderActive($active) failed: $error');
  }
}

/// Android 采集状态（授权状态机 + AudioRecord 已读帧数），例如
/// `CAPTURING frames=12345`。非 Android 或异常时返回空串。
Future<String> captureStatus() async {
  if (!Platform.isAndroid) return '';
  try {
    return await platformChannel.invokeMethod<String>('captureStatus') ?? '';
  } on Object catch (error) {
    debugPrint('platform_channel: captureStatus failed: $error');
    return '';
  }
}

/// Android 应用私有目录（`context.filesDir`）。日志写在它的 `logs/` 子目录，
/// 不用 cache——cache 会被系统随时清理。非 Android 或异常时返回 null。
Future<String?> androidFilesDir() async {
  if (!Platform.isAndroid) return null;
  try {
    final dir = await platformChannel.invokeMethod<String>('logDir');
    return (dir != null && dir.isNotEmpty) ? dir : null;
  } on Object catch (error) {
    debugPrint('platform_channel: logDir failed: $error');
    return null;
  }
}

/// Whether Android battery optimization is already ignored for this app.
/// Non-Android platforms or channel errors return `true` (never show banner).
Future<bool> isIgnoringBatteryOptimizations() async {
  if (!Platform.isAndroid) return true;
  try {
    return await platformChannel.invokeMethod<bool>(
          'isIgnoringBatteryOptimizations',
        ) ??
        true;
  } on Object catch (error) {
    debugPrint(
      'platform_channel: isIgnoringBatteryOptimizations failed: $error',
    );
    return true;
  }
}

/// Opens the Android battery optimization allowlist settings page.
Future<void> openBatteryOptimizationSettings() async {
  if (!Platform.isAndroid) return;
  try {
    await platformChannel.invokeMethod<void>('openBatteryOptimizationSettings');
  } on Object catch (error) {
    debugPrint(
      'platform_channel: openBatteryOptimizationSettings failed: $error',
    );
  }
}

/// Current Android audio output device summary.
/// Returns `({bool isBluetooth, String name})` or null on non-Android / error.
Future<({bool isBluetooth, String name})?> androidOutputAudioDevice() async {
  if (!Platform.isAndroid) return null;
  try {
    final raw = await platformChannel.invokeMapMethod<String, dynamic>(
      'outputAudioDevice',
    );
    if (raw == null) return null;
    final isBt = raw['isBluetooth'] == true;
    final name = (raw['name'] as String?)?.trim() ?? '';
    return (isBluetooth: isBt, name: name);
  } on Object catch (error) {
    debugPrint('platform_channel: outputAudioDevice failed: $error');
    return null;
  }
}
