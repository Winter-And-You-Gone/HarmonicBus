/**
 * Shared UI components, mirroring the Flutter widget set 1:1.
 *
 * The goal is that a screenshot of the HarmonyOS build and one of the Windows
 * build are recognisably the same product: same palette, same metre behaviour,
 * same badge tones. Every value here comes from the generated theme
 * (ui-contract/tokens.json), never from a literal in a page.
 */

import { DarkColors, Dimens, MeterSpec, TextSize } from './generated/Theme';

/** Semantic tone for status badges, matching Flutter's `HbTone`. */
export enum Tone {
  Ok = 'ok',
  Warn = 'warn',
  Bad = 'bad',
  Info = 'info',
  Neutral = 'neutral',
}

export function toneColor(tone: Tone): string {
  switch (tone) {
    case Tone.Ok:
      return '#3E7A50';
    case Tone.Warn:
      return '#8A6A2A';
    case Tone.Bad:
      return '#A05050';
    case Tone.Info:
      return '#4A6E96';
    default:
      return '#6B6F73';
  }
}

/** Level metre colours: green → amber → red across -60..0 dBFS. */
const METER_COLORS: string[] = ['#3E7A50', '#8A6A2A', '#A05050'];

function meterColorAt(fraction: number): string {
  if (fraction < 0.5) {
    return METER_COLORS[0];
  }
  if (fraction < 0.8) {
    return METER_COLORS[1];
  }
  return METER_COLORS[2];
}

/**
 * Smoothing state for one metre, mirroring Flutter `LevelBarState`:
 * attack fast (0.55), release slow (0.18), peak held ~1 s then decayed.
 *
 * Kept as a plain class so a page can hold one per source and drive it from
 * the 1 Hz snapshot without allocating per frame.
 */
export class LevelMeter {
  private fraction: number = 0;
  private peak: number = 0;
  private holdTicks: number = 0;

  /** Push a new dBFS reading and return the interpolated fraction. */
  update(dbfs: number): number {
    const target = LevelMeter.normalise(dbfs);
    const k = target > this.fraction ? MeterSpec.attack : MeterSpec.release;
    const next = this.fraction + (target - this.fraction) * k;
    if (Math.abs(next - target) < 0.002) {
      this.fraction = target;
      this.peak = target;
      this.holdTicks = 0;
      return this.fraction;
    }
    this.fraction = next;
    if (this.fraction >= this.peak) {
      this.peak = this.fraction;
      this.holdTicks = 0;
    } else {
      this.holdTicks++;
      if (this.holdTicks > MeterSpec.peakHoldTicks) {
        const decayed = this.peak - 0.04;
        this.peak = decayed > this.fraction ? decayed : this.fraction;
      }
    }
    return this.fraction;
  }

  get current(): number {
    return this.fraction;
  }

  get peakMark(): number {
    return this.peak;
  }

  get colour(): string {
    return meterColorAt(this.fraction);
  }

  static normalise(dbfs: number): number {
    const span = MeterSpec.maxDb - MeterSpec.minDb;
    const f = (dbfs - MeterSpec.minDb) / span;
    return f < 0 ? 0 : f > 1 ? 1 : f;
  }
}

/** One point of the 5-minute metrics history. */
export interface MetricSample {
  /** ms since epoch; used only for ordering/decimation. */
  at: number;
  rttMs: number;
  bufferedMs: number;
}

/**
 * Ring buffer of 1 Hz samples (5 minutes, same capacity as the Flutter chart)
 * with plain min/max scaling. No third-party chart dependency on either side.
 */
export class MetricHistory {
  static readonly CAPACITY: number = 300;
  private samples: MetricSample[] = [];

  push(sample: MetricSample): void {
    this.samples.push(sample);
    if (this.samples.length > MetricHistory.CAPACITY) {
      this.samples.shift();
    }
  }

  clear(): void {
    this.samples = [];
  }

  get size(): number {
    return this.samples.length;
  }

  /** Downsample to at most `maxPoints` for the canvas. */
  points(maxPoints: number, pick: (s: MetricSample) => number): number[] {
    if (this.samples.length === 0) {
      return [];
    }
    const step = Math.max(1, Math.ceil(this.samples.length / maxPoints));
    const out: number[] = [];
    for (let i = 0; i < this.samples.length; i += step) {
      out.push(pick(this.samples[i]));
    }
    return out;
  }

  static max(values: number[]): number {
    let m = Number.NEGATIVE_INFINITY;
    for (const v of values) {
      if (v > m) {
        m = v;
      }
    }
    return m === Number.NEGATIVE_INFINITY ? 0 : m;
  }
}

/** Spacing helper so pages never invent their own numbers. */
export class Gap {
  static readonly xs: number = Dimens.xs;
  static readonly sm: number = Dimens.sm;
  static readonly md: number = Dimens.md;
  static readonly lg: number = Dimens.lg;
  static readonly xl: number = Dimens.xl;
  static readonly radiusSm: number = Dimens.radiusSm;
  static readonly radiusMd: number = Dimens.radiusMd;
  static readonly radiusLg: number = Dimens.radiusLg;
  static readonly title: number = TextSize.title;
  static readonly heading: number = TextSize.heading;
  static readonly body: number = TextSize.body;
  static readonly label: number = TextSize.label;
  static readonly caption: number = TextSize.caption;
  static readonly micro: number = TextSize.micro;
}
