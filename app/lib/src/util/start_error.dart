import 'package:flutter/material.dart';

import '../l10n/strings.dart';
import '../theme/generated/tokens.g.dart';

/// Maps a bridge failure to a short, actionable sentence.
///
/// The Rust session layer reports `anyhow` chains such as
/// `bind control TCP 0.0.0.0:46000: ... Address already in use`. Matching on
/// the stable context prefixes (not OS error text alone) keeps this mapping
/// useful across Windows and Android while still falling back to the raw
/// first line when the cause is unknown.
String describeBridgeError(
  Strings s,
  Object error, {
  required bool receiver,
  bool stopping = false,
}) {
  final raw = error.toString();
  final lower = raw.toLowerCase();
  // 接收端没勾选这台设备：给可操作的原因，而不是笼统的连接失败。
  // token 由 hb_net::NOT_SELECTED_REASON 定义，是线上一等值，精确匹配。
  // 第二行操作提示由 [bridgeErrorHint] 提供，展示层（showBridgeError）拼上。
  if (!receiver && !stopping && lower.contains('not-selected')) {
    return s.receiverNotSelected;
  }
  bool has(List<String> needles) => needles.any(lower.contains);

  if (receiver) {
    // Audio is checked first: a UDP bind failure can also carry the generic
    // "address already in use" text, but the port to name differs.
    if (has(['bind audio udp'])) {
      return s.errAudioPortBusy;
    }
    if (has([
      'unsupported device mix format',
      'unsupported output format',
      'unsupported format',
    ])) {
      return s.errAudioFormat;
    }
    if (has([
      'bind control tcp',
      'os error 10048',
      'address already in use',
      'only one usage of each socket address',
      'address in use',
    ])) {
      return s.errControlPortBusy;
    }
    if (has([
      'open default output',
      'audio device unavailable',
      'wasapi backend error',
      'oboe backend error',
      'no audio output device',
    ])) {
      return s.errNoOutputDevice;
    }
  } else {
    if (has([
      'to_socket_addrs',
      'invalid socket address',
      'failed to lookup address',
      'did not resolve',
      'peer address',
      'name or service not known',
      'nodename nor servname',
      'no address associated with hostname',
      'name does not resolve',
    ])) {
      return s.errSenderHost;
    }
    if (has([
      'start loopback capture',
      'audio device unavailable',
      'wasapi backend error',
    ])) {
      return s.errCapture;
    }
  }
  if (has([
    'not supported',
    'unsupported',
    'windows-only',
    'android-only',
    'not available on this platform',
  ])) {
    return s.errUnsupported;
  }
  final template = stopping ? s.errStopFailedFmt : s.errStartFailedFmt;
  return template.replaceFirst('{detail}', _firstLine(raw));
}

/// Second-line hint for the "receiver did not select this device" mapping,
/// or null when the error maps to something else.
///
/// Kept separate from [describeBridgeError] (whose return value is asserted
/// verbatim in tests): the display layer composes main sentence + hint, so
/// wherever `receiverNotSelected` is shown the hint always rides along.
String? bridgeErrorHint(
  Strings s,
  Object error, {
  required bool receiver,
  bool stopping = false,
}) {
  final lower = error.toString().toLowerCase();
  // 与 describeBridgeError 的 not-selected 分支同一个判据（同一 token）。
  if (!receiver && !stopping && lower.contains('not-selected')) {
    return s.receiverNotSelectedHint;
  }
  return null;
}

/// Shows the friendly sentence in a SnackBar; "详情" opens the raw error,
/// which is what a user should copy into a bug report.
void showBridgeError(
  BuildContext context,
  Strings s,
  Object error, {
  required bool receiver,
  bool stopping = false,
}) {
  final message = describeBridgeError(
    s,
    error,
    receiver: receiver,
    stopping: stopping,
  );
  final hint = bridgeErrorHint(
    s,
    error,
    receiver: receiver,
    stopping: stopping,
  );
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Text(hint == null ? message : '$message\n$hint'),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 6),
      action: SnackBarAction(
        label: s.errorDetails,
        onPressed: () {
          messenger.hideCurrentSnackBar();
          if (!context.mounted) return;
          showDialog<void>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: Text(s.errorDetailsTitle),
              content: SingleChildScrollView(
                child: SelectableText(
                  error.toString(),
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: TokText.labelSmall,
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: Text(s.close),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

String _firstLine(String raw) {
  final line = raw.split('\n').first.trim();
  if (line.isEmpty) return raw.trim();
  return line.length <= 160 ? line : '${line.substring(0, 157)}…';
}
