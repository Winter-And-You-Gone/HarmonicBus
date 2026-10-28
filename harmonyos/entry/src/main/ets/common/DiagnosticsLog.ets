/**
 * In-memory diagnostics log (never written to disk), mirroring the Flutter
 * `DiagnosticsLog`: one line per second while sending, so a field report can be
 * screenshotted or copied.
 *
 * `dt` is the gap since the previous line — normally ≈1.00 s. A line well above
 * 1.2 s means the ArkTS timer itself was frozen/throttled (an OS background
 * policy problem), which is *not* a network symptom. That distinction is the
 * whole reason this log exists.
 *
 * Fixed-capacity ring: oldest lines are dropped; cleared on process exit.
 */

const CAPACITY = 240;

export class DiagnosticsLog {
  private static lines: string[] = [];
  private static lastAt: number = 0;

  /** Append one line, prefixed with wall-clock time and the gap since the last. */
  static add(message: string): void {
    const now = Date.now();
    const dt = DiagnosticsLog.lastAt === 0 ? 0 : (now - DiagnosticsLog.lastAt) / 1000;
    DiagnosticsLog.lastAt = now;

    const gap = dt === 0 ? '' : ` dt=${dt.toFixed(2)}`;
    const slow = dt > 1.2 ? ' !!GAP' : '';
    DiagnosticsLog.lines.push(`${DiagnosticsLog.clock(now)}${gap}${slow} ${message}`);
    if (DiagnosticsLog.lines.length > CAPACITY) {
      DiagnosticsLog.lines.splice(0, DiagnosticsLog.lines.length - CAPACITY);
    }
  }

  static snapshot(): string[] {
    return DiagnosticsLog.lines.slice();
  }

  static clear(): void {
    DiagnosticsLog.lines = [];
    DiagnosticsLog.lastAt = 0;
  }

  /** Last `n` lines joined, ready to copy. */
  static tail(n: number): string {
    const start = DiagnosticsLog.lines.length > n ? DiagnosticsLog.lines.length - n : 0;
    return DiagnosticsLog.lines.slice(start).join('\n');
  }

  static get isEmpty(): boolean {
    return DiagnosticsLog.lines.length === 0;
  }

  private static clock(ms: number): string {
    const d = new Date(ms);
    const pad = (v: number, width: number): string => v.toString().padStart(width, '0');
    return `${pad(d.getHours(), 2)}:${pad(d.getMinutes(), 2)}:${pad(d.getSeconds(), 2)}.${pad(d.getMilliseconds(), 3)}`;
  }
}
