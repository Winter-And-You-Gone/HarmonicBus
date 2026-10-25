import '../bridge/api.dart';
import '../l10n/strings.dart';

/// 增益展示：-60 显示为下限值，正数带 + 号；UI 滑条为 1dB 步进，整数即精确。
String fmtDb(double db) {
  final v = db.clamp(minGainDb, maxGainDb);
  if (v <= minGainDb) return '-60 dB';
  final rounded = v.round();
  return '${rounded > 0 ? '+' : ''}$rounded dB';
}

String fmtMs(double ms) => '${ms.round()} ms';

String fmtPct(double pct) => '${pct.toStringAsFixed(1)} %';

/// 链路状态 → 文案（首页角色卡与采集端页共用）。
String linkStateLabel(Strings s, SenderLinkState state) => switch (state) {
      SenderLinkState.idle => s.linkIdle,
      SenderLinkState.connecting => s.linkConnecting,
      SenderLinkState.connected => s.linkConnected,
      SenderLinkState.reconnecting => s.linkReconnecting,
    };
