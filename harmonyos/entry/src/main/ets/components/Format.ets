/**
 * Pure display formatting helpers shared by HarmonyOS views.
 * Semantics match Flutter's util/format.dart.
 */

/** fmtMs: round to integer + ` ms`. */
export function fmtMsVal(ms: number): string {
  return `${Math.round(ms)} ms`;
}

/** fmtPct: one decimal + space + `%`. */
export function fmtPctVal(pct: number): string {
  return `${pct.toFixed(1)} %`;
}

/** fmtDb: clamp to [-60, 12], -60 is floor label, positive carries `+`. */
export function dbLabel(db: number): string {
  const v = Math.max(-60, Math.min(12, db));
  if (v <= -60) {
    return '-60 dB';
  }
  const rounded = Math.round(v);
  return `${rounded > 0 ? '+' : ''}${rounded} dB`;
}
