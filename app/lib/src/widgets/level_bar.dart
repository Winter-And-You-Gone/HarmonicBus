import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// 电平条：输入 dBFS，内部 20fps（50ms）平滑趋近目标——攻击快、释放慢，
/// 带峰值保持；收敛后停表，目标变化（didUpdateWidget）再恢复，静止不空转。
///
/// 视觉：细轨（令牌 meter.height）+ radius 2；填充绿→黄→红（ZCode 语义色），
/// 无发光。高度默认读令牌（此前硬编码 6，令牌是 8，鸿蒙端一直按令牌取 8）。
class LevelBar extends StatefulWidget {
  const LevelBar({
    super.key,
    required this.dbfs,
    this.minDb = -60,
    this.maxDb = 0,
    this.height,
  });

  final double dbfs;
  final double minDb;
  final double maxDb;

  /// null = 用令牌 meter.height。
  final double? height;

  @override
  State<LevelBar> createState() => LevelBarState();
}

class LevelBarState extends State<LevelBar> {
  static const _frameInterval = Duration(milliseconds: 50); // 20fps
  static const _convergeEps = 0.002; // 归一化 0.002 ≈ 0.12 dB，肉眼不可辨

  Timer? _timer;
  double _fraction = 0;
  double _peak = 0;
  int _holdTicks = 0;

  /// 当前显示电平（0..1 归一化），供测试断言。
  @visibleForTesting
  double get fraction => _fraction;

  /// 当前峰值标记位置（0..1），供测试断言。
  @visibleForTesting
  double get peak => _peak;

  double get _target =>
      ((widget.dbfs - widget.minDb) / (widget.maxDb - widget.minDb)).clamp(
        0.0,
        1.0,
      );

  bool get _converged =>
      (_target - _fraction).abs() < _convergeEps &&
      (_target - _peak).abs() < _convergeEps;

  @override
  void initState() {
    super.initState();
    _fraction = _target;
    _peak = _fraction;
    if (!_converged) _startTimer();
  }

  @override
  void didUpdateWidget(LevelBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final targetMoved =
        widget.dbfs != oldWidget.dbfs ||
        widget.minDb != oldWidget.minDb ||
        widget.maxDb != oldWidget.maxDb;
    if (targetMoved && !_converged) _startTimer();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startTimer() {
    _timer ??= Timer.periodic(_frameInterval, (_) => _tick());
  }

  void _tick() {
    final target = _target;
    final k = target > _fraction ? 0.55 : 0.18; // 攻快释慢
    final next = _fraction + (target - _fraction) * k;
    if ((next - _fraction).abs() < _convergeEps &&
        (next - _peak).abs() < _convergeEps) {
      _timer?.cancel();
      _timer = null;
      _fraction = target;
      _peak = target;
      return; // 收敛：停表，不再调度重绘
    }
    setState(() {
      _fraction = next;
      if (_fraction >= _peak) {
        _peak = _fraction;
        _holdTicks = 0;
      } else {
        _holdTicks++;
        if (_holdTicks > 20) {
          // 保持 ~1s 后缓降峰值
          final decayed = _peak - 0.04;
          _peak = decayed > _fraction ? decayed : _fraction;
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return SizedBox(
      height: widget.height ?? TokMeter.height,
      width: double.infinity,
      child: CustomPaint(
        painter: _MeterPainter(
          fraction: _fraction,
          peak: _peak,
          trackColor: c.track,
          peakColor: c.foreground,
          meter: [c.ok, c.warn, c.bad],
        ),
      ),
    );
  }
}

class _MeterPainter extends CustomPainter {
  const _MeterPainter({
    required this.fraction,
    required this.peak,
    required this.trackColor,
    required this.peakColor,
    required this.meter,
  });

  final double fraction;
  final double peak;
  final Color trackColor;
  final Color peakColor;
  final List<Color> meter;

  @override
  void paint(Canvas canvas, Size size) {
    const radius = Radius.circular(Dimens.radiusXs);
    final track = RRect.fromRectAndRadius(Offset.zero & size, radius);
    canvas.drawRRect(track, Paint()..color = trackColor);
    if (fraction > 0.001) {
      canvas.save();
      canvas.clipRRect(track);
      final rect = Rect.fromLTWH(0, 0, size.width * fraction, size.height);
      canvas.drawRect(
        rect,
        Paint()
          ..shader = ui.Gradient.linear(
            rect.topLeft,
            rect.topRight,
            meter,
            const [0.0, 0.78, 1.0],
          ),
      );
      canvas.restore();
    }
    // 峰值保持：1px 竖线（深色 45%），不抢主色。
    final px = (size.width * peak).clamp(0.0, size.width - 1.0);
    canvas.drawRect(
      Rect.fromLTWH(px, 0, 1, size.height),
      Paint()..color = peakColor.withValues(alpha: 0.45),
    );
  }

  @override
  bool shouldRepaint(_MeterPainter old) =>
      old.fraction != fraction ||
      old.peak != peak ||
      old.trackColor != trackColor;
}
