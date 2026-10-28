/**
 * Localisation for the HarmonyOS UI.
 *
 * The tables come from the cross-platform contract (ui-contract/strings.*.json,
 * generated into ./generated/Strings.ets), so every string the user sees here
 * is byte-identical to the Flutter build's. Nothing in a page may hardcode
 * Chinese or English copy — that is what caused the two UIs to drift before.
 *
 * `LocaleStore` owns the persisted choice (AppStorage) and notifies pages via
 * a version counter, because ArkTS @State cannot watch a static object.
 */
import { EN, StringsTable, ZH } from './generated/Strings';

export enum AppLocale {
  Zh = 'zh',
  En = 'en',
}

const STORAGE_KEY = 'hb.locale';

/** Current table for a locale. */
export function table(locale: AppLocale): StringsTable {
  return locale === AppLocale.En ? EN : ZH;
}

/**
 * Stored locale, defaulting to Chinese (matching the Flutter app's default and
 * the product's primary market).
 */
export class LocaleStore {
  static current(): AppLocale {
    const raw = AppStorage.get<string>(STORAGE_KEY);
    return raw === AppLocale.En ? AppLocale.En : AppLocale.Zh;
  }

  static set(locale: AppLocale): void {
    AppStorage.setOrCreate(STORAGE_KEY, locale);
  }

  /** Human label for the language picker (each in its own language). */
  static label(locale: AppLocale): string {
    return locale === AppLocale.En ? 'English' : '中文';
  }
}

/**
 * Format a `{placeholder}` template. The Flutter String tables use the same
 * convention (`bufferTargetFmt` = "目标水位 {ms} ms"), so both platforms
 * substitute identically.
 */
export function fmt(template: string, key: string, value: string): string {
  return template.replace(`{${key}}`, value);
}
