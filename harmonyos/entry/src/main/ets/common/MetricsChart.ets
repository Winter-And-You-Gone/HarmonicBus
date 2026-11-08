/**
 * Metrics line chart for the receiver cards — the ArkTS twin of the Flutter
 * `MetricsChart`.
 *
 * Shows the last 5 minutes at 1 Hz: RTT as the primary line, jitter-buffer
 * watermark as a second line, plus a dashed target line so a viewer can see
 * whether the buffer is riding at the intended depth. Pure Canvas drawing, no
 * chart dependency (the Flutter side made the same call).
 *
 * Redraw policy: the page calls `redraw()` once per 1 Hz snapshot rather than
 * scheduling its own animation timer — the data only changes at 1 Hz, so a
 * higher frame rate would just burn battery on a static picture.
 */

import { MetricHistory, MetricSample } from './Widgets';
import { ChartSpec, Colors } from './generated/Theme';

/** Colours for the two series come from the shared palette (same as Flutter). */
const RTT_COLOUR = Colors.chartRtt;
const BUFFER_COLOUR = Colors.chartSecond;
const TARGET_COLOUR = Colors.foregroundSubtlest;

const PADDING_LEFT = 2;
const PADDING_RIGHT = 2;
const PADDING_TOP = 4;
const PADDING_BOTTOM = 4;

export class MetricsChart {
  private readonly settings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private width: number = 0;
  private height: number = 0;

  /** The Canvas component binds to this context. */
  context(): CanvasRenderingContext2D {
    return this.ctx;
  }

  /** Called by `Canvas.onReady` with the real drawing area size. */
  resize(width: number, height: number): void {
    this.width = width;
    this.height = height;
  }

  /**
   * Draw one frame.
   *
   * `targetMs` is the session's jitter target; the dashed line marks it.
   * When history is empty (first second after join) only the frame is drawn.
   */
  redraw(history: MetricHistory, targetMs: number): void {
    if (this.width <= 0 || this.height <= 0) {
      return;
    }
    const ctx = this.ctx;
    ctx.clearRect(0, 0, this.width, this.height);
    if (history.size === 0) {
      return;
    }

    const plotWidth = this.width - PADDING_LEFT - PADDING_RIGHT;
    const plotHeight = this.height - PADDING_TOP - PADDING_BOTTOM;
    if (plotWidth <= 0 || plotHeight <= 0) {
      return;
    }

    const rtt = history.points(120, (s: MetricSample) => s.rttMs);
    const buffer = history.points(120, (s: MetricSample) => s.bufferedMs);
    // Shared scale, same formula as the Flutter chart: maxY = max(60, peak*1.15).
    // The target line is drawn clamped into the same range (yFor clamps).
    const peak = Math.max(history.maxOf((s: MetricSample) => s.rttMs),
      history.maxOf((s: MetricSample) => s.bufferedMs));
    const ceiling = Math.max(60, peak * 1.15);

    // Dashed target watermark.
    ctx.save();
    ctx.strokeStyle = TARGET_COLOUR;
    ctx.lineWidth = 1;
    ctx.setLineDash([4, 3]);
    const targetY = this.yFor(targetMs, ceiling, plotHeight);
    ctx.beginPath();
    ctx.moveTo(PADDING_LEFT, targetY);
    ctx.lineTo(PADDING_LEFT + plotWidth, targetY);
    ctx.stroke();
    ctx.restore();

    // Buffer first so the RTT line stays on top where it matters.
    this.drawSeries(buffer, BUFFER_COLOUR, plotWidth, plotHeight, ceiling);
    this.drawSeries(rtt, RTT_COLOUR, plotWidth, plotHeight, ceiling);
  }

  private drawSeries(
    values: number[],
    colour: string,
    plotWidth: number,
    plotHeight: number,
    ceiling: number,
  ): void {
    if (values.length < 2) {
      return;
    }
    const ctx = this.ctx;
    ctx.strokeStyle = colour;
    ctx.lineWidth = ChartSpec.lineWidth;
    ctx.beginPath();
    for (let i = 0; i < values.length; i++) {
      const x = PADDING_LEFT + (plotWidth * i) / (values.length - 1);
      const y = this.yFor(values[i], ceiling, plotHeight);
      if (i === 0) {
        ctx.moveTo(x, y);
      } else {
        ctx.lineTo(x, y);
      }
    }
    ctx.stroke();
  }

  private yFor(value: number, ceiling: number, plotHeight: number): number {
    const clamped = value < 0 ? 0 : value > ceiling ? ceiling : value;
    return PADDING_TOP + plotHeight * (1 - clamped / ceiling);
  }
}
