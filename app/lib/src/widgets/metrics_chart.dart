import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/palette.dart';

/// 每源指标折线图：最近 5 分钟（1 Hz 快照）的 RTT 与抖动缓冲水位。
///
/// 自己订阅 `receiverSnapshotStream`（broadcast，可多订阅），按 streamId
/// 过滤；源消失时随卡片一起销毁。纯 CustomPainter，无第三方图表依赖。
class MetricsChart extends StatefulWidget {
  const MetricsChart({
    super.key,
    required this.streamId,
    required this.targetMs,
    this.maxGapMs = 0,
    this.avgGapMs = 0,
  });

  final int streamId;

  /// 该源当前生效的抖动目标水位（画虚线参考线）。自适应时随源快照实时
  /// 变化；≤0 表示快照尚未携带目标，参考线不画。
  final double targetMs;

  /// 会话级逐包到达间隔（AudioRelay 式“延迟”指标）：max 量化链路断档。
  final double maxGapMs;
  final double avgGapMs;

  @override
  State<MetricsChart> createState() => _MetricsChartState();
}

class _MetricsChartState extends State<MetricsChart> {
  /// 5 分钟 @1 Hz。
  static const _capacity = 300;
  final List<_Sample> _samples = [];
  StreamSubscription<ReceiverSnapshot>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = context.read<HarmonicBusBridge>().receiverSnapshotStream.listen(
      _onSnapshot,
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _onSnapshot(ReceiverSnapshot snap) {
    SourceSnapshot? src;
    for (final s in snap.sources) {
      if (s.streamId == widget.streamId) {
        src = s;
        break;
      }
    }
    final found = src;
    if (found == null || !mounted) return;
    setState(() {
      _samples.add(_Sample(found.rttMs, found.bufferedMs));
      if (_samples.length > _capacity) _samples.removeAt(0);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final s = context.watch<SettingsController>().strings;
    if (_samples.length < 2) {
      return SizedBox(
        height: 40,
        child: Center(
          child: Text(
            s.chartWindow,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: c.textTertiary),
          ),
        ),
      );
    }
    final last = _samples.last;
    final peak = _samples.fold<double>(
      0,
      (m, x) => math.max(m, math.max(x.rtt, x.buffer)),
    );
    final maxY = math.max(60.0, peak * 1.15);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            _LegendDot(color: c.chartRtt, label: s.rtt),
            const SizedBox(width: 4),
            Text(
              '${last.rtt.toStringAsFixed(0)} ms',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(width: Dimens.md),
            _LegendDot(color: c.chartBuffer, label: s.buffer),
            const SizedBox(width: 4),
            Text(
              '${last.buffer.toStringAsFixed(0)} ms',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(width: Dimens.md),
            _LegendDot(color: c.textTertiary, label: s.gapLabel),
            const SizedBox(width: 4),
            Text(
              '${widget.maxGapMs.toStringAsFixed(0)}/'
              '${widget.avgGapMs.toStringAsFixed(1)} ms',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
        Text(
          '${s.chartWindow} · 0–${maxY.toStringAsFixed(0)} ms',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: c.textTertiary),
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: 56,
          child: CustomPaint(
            painter: _ChartPainter(
              samples: List<_Sample>.unmodifiable(_samples),
              maxY: maxY,
              targetMs: widget.targetMs,
              grid: c.grid,
              targetLine: c.borderHover,
              rtt: c.chartRtt,
              buffer: c.chartBuffer,
            ),
            size: Size.infinite,
          ),
        ),
      ],
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(1),
          ),
        ),
        const SizedBox(width: 4),
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}

class _Sample {
  const _Sample(this.rtt, this.buffer);

  final double rtt;
  final double buffer;
}

class _ChartPainter extends CustomPainter {
  const _ChartPainter({
    required this.samples,
    required this.maxY,
    required this.targetMs,
    required this.grid,
    required this.targetLine,
    required this.rtt,
    required this.buffer,
  });

  final List<_Sample> samples;
  final double maxY;
  final double targetMs;
  final Color grid;
  final Color targetLine;
  final Color rtt;
  final Color buffer;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (var i = 0; i <= 2; i++) {
      final y = size.height * i / 2;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    // 目标水位参考线：比网格更深一档的虚线。目标无效（≤0）时不画，
    // 否则会贴着底边冒充一条"0ms 目标"。
    if (targetMs > 0) {
      final targetY = size.height - (targetMs / maxY) * size.height;
      final dashPaint = Paint()
        ..color = targetLine
        ..strokeWidth = 1;
      for (double x = 0; x < size.width; x += 6) {
        canvas.drawLine(Offset(x, targetY), Offset(x + 3, targetY), dashPaint);
      }
    }

    _drawLine(canvas, size, (s) => s.rtt, rtt);
    _drawLine(canvas, size, (s) => s.buffer, buffer);
  }

  void _drawLine(
    Canvas canvas,
    Size size,
    double Function(_Sample) value,
    Color color,
  ) {
    final path = Path();
    final n = samples.length;
    for (var i = 0; i < n; i++) {
      final x = n == 1 ? 0.0 : size.width * i / (n - 1);
      final v = value(samples[i]).clamp(0.0, maxY);
      final y = size.height - (v / maxY) * size.height;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _ChartPainter old) {
    if (old.samples.length != samples.length ||
        old.maxY != maxY ||
        old.targetMs != targetMs ||
        old.grid != grid ||
        old.targetLine != targetLine) {
      return true;
    }
    if (samples.isEmpty) return false;
    final a = samples.last;
    final b = old.samples.last;
    return a.rtt != b.rtt || a.buffer != b.buffer;
  }
}
