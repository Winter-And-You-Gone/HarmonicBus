import { fileIo as fs } from '@kit.CoreFileKit';

/**
 * Diagnostics log, written to the app's own sandbox directory.
 *
 * Replaces the old in-memory ring buffer + on-screen card: one line per second
 * while sending, appended to `<filesDir>/logs/app-YYYY-MM-DD.log`.
 *
 * Retention: files older than 24 h are deleted on start and whenever the day
 * rolls over, so the directory can never grow without bound.
 *
 * `dt` is the gap since the previous line — normally ≈1.00 s. A line well above
 * 1.2 s means the ArkTS timer itself was frozen/throttled (an OS background
 * policy problem), which is *not* a network symptom. That distinction is the
 * whole reason this log exists.
 *
 * Every file operation is best-effort: if anything fails logging is disabled
 * silently. Logging must never break sending or playback.
 */

const RETENTION_MS = 24 * 60 * 60 * 1000;
const PREFIX = 'app-';
const SUFFIX = '.log';

export class DiagnosticsLog {
  /** `<filesDir>/logs`; empty string = logging unavailable. */
  private static dir: string = '';
  /** Day stamp of the file currently in use (`YYYY-MM-DD`), '' = not yet opened. */
  private static day: string = '';
  private static lastAt: number = 0;

  /**
   * Point the log at the ability's `filesDir` and prune stale files.
   * Call once from `EntryAbility.onCreate`. Idempotent.
   */
  static init(filesDir: string): void {
    if (DiagnosticsLog.dir.length > 0) {
      return;
    }
    try {
      const base = `${filesDir}/logs`;
      if (!fs.accessSync(base)) {
        fs.mkdirSync(base, true);
      }
      DiagnosticsLog.dir = base;
      DiagnosticsLog.prune(Date.now());
      DiagnosticsLog.add('app start (HarmonyOS)');
    } catch (error) {
      DiagnosticsLog.dir = '';
    }
  }

  /** True when a log file is actually being written. */
  static get enabled(): boolean {
    return DiagnosticsLog.dir.length > 0;
  }

  /** Append one line, prefixed with wall-clock time and the gap since the last. */
  static add(message: string): void {
    if (DiagnosticsLog.dir.length === 0) {
      return;
    }
    const now = Date.now();
    const dt = DiagnosticsLog.lastAt === 0 ? 0 : (now - DiagnosticsLog.lastAt) / 1000;
    DiagnosticsLog.lastAt = now;

    const gap = dt === 0 ? '' : ` dt=${dt.toFixed(2)}`;
    const slow = dt > 1.2 ? ' !!GAP' : '';
    const line = `${DiagnosticsLog.stamp(now)}${gap}${slow} ${message}\n`;

    const day = DiagnosticsLog.dayOf(now);
    if (day !== DiagnosticsLog.day) {
      DiagnosticsLog.day = day;
      DiagnosticsLog.prune(now);
    }
    DiagnosticsLog.append(day, line);
  }

  /** Path of today's file ('' when logging is unavailable). */
  static currentFilePath(): string {
    if (DiagnosticsLog.dir.length === 0) {
      return '';
    }
    return `${DiagnosticsLog.dir}/${PREFIX}${DiagnosticsLog.dayOf(Date.now())}${SUFFIX}`;
  }

  private static append(day: string, line: string): void {
    const path = `${DiagnosticsLog.dir}/${PREFIX}${day}${SUFFIX}`;
    try {
      // 每秒一次 append：开-写-关，不持有文件句柄，进程被杀也不会留半截缓冲。
      const file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND);
      fs.writeSync(file.fd, line);
      fs.closeSync(file);
    } catch (error) {
      // 写失败就停用，避免每秒抛一次。
      DiagnosticsLog.dir = '';
    }
  }

  /** Delete `app-*.log` files older than the retention window. */
  private static prune(now: number): void {
    if (DiagnosticsLog.dir.length === 0) {
      return;
    }
    try {
      const names = fs.listFileSync(DiagnosticsLog.dir);
      for (const name of names) {
        if (!name.startsWith(PREFIX) || !name.endsWith(SUFFIX)) {
          continue;
        }
        try {
          const stat = fs.statSync(`${DiagnosticsLog.dir}/${name}`);
          // Stat.mtime 是秒级时间戳。
          if (now - stat.mtime * 1000 > RETENTION_MS) {
            fs.unlinkSync(`${DiagnosticsLog.dir}/${name}`);
          }
        } catch (error) {
          // 单个文件删不掉不影响其它。
        }
      }
    } catch (error) {
      // 目录列举失败：忽略。
    }
  }

  private static dayOf(ms: number): string {
    const d = new Date(ms);
    const pad = (v: number): string => v.toString().padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  }

  private static stamp(ms: number): string {
    const d = new Date(ms);
    const pad = (v: number, width: number): string => v.toString().padStart(width, '0');
    return `${DiagnosticsLog.dayOf(ms)} ${pad(d.getHours(), 2)}:${pad(d.getMinutes(), 2)}:`
      + `${pad(d.getSeconds(), 2)}.${pad(d.getMilliseconds(), 3)}`;
  }
}
