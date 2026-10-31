import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 接收端设备勾选的持久化（2026-11-01，接收端设备列表）。
///
/// 键就是**设备名**：改名即视为另一台设备，旧勾选自动失效——这是刻意的
/// （用户裁定）。设备名是接收端 hello 里的身份，改名后新名字不在集合里，
/// 自然不会被放行，也不会被邀请。
///
/// 「全部接收」是独立开关，与名单互斥语义：开着时名单仍然保存，关掉它
/// 就会回到之前的逐台勾选，不会丢配置。
class SenderSelectionStore {
  const SenderSelectionStore();

  static const keyAcceptAll = 'receiver.acceptAll';
  static const keySelected = 'receiver.selected';
  static const keyInvite = 'receiver.invite';

  /// 读取：`(全部接收?, 已勾选设备名, 需要主动邀请的设备名)`。
  ///
  /// 邀请集合单独存，因为它的语义是"我要立刻收到它"，而勾选是"允许它进"：
  /// 用户可能在设备离线时先勾上（等它回来），这时不该对它发邀请。
  Future<({bool acceptAll, Set<String> selected, Set<String> invite})>
  load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final selected = prefs.getStringList(keySelected) ?? const <String>[];
      final invite = prefs.getStringList(keyInvite) ?? const <String>[];
      return (
        acceptAll: prefs.getBool(keyAcceptAll) ?? true,
        selected: <String>{...selected},
        invite: <String>{...invite},
      );
    } on Object catch (error) {
      debugPrint('SenderSelectionStore: load failed: $error');
      return (
        acceptAll: true,
        selected: const <String>{},
        invite: const <String>{},
      );
    }
  }

  Future<void> saveAcceptAll(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(keyAcceptAll, value);
    } on Object catch (error) {
      debugPrint('SenderSelectionStore: saveAcceptAll failed: $error');
    }
  }

  Future<void> saveSelected(Set<String> names) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(keySelected, names.toList()..sort());
    } on Object catch (error) {
      debugPrint('SenderSelectionStore: saveSelected failed: $error');
    }
  }

  Future<void> saveInvite(Set<String> names) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(keyInvite, names.toList()..sort());
    } on Object catch (error) {
      debugPrint('SenderSelectionStore: saveInvite failed: $error');
    }
  }
}
