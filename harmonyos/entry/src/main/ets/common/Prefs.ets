/**
 * 轻量配置存储：与 Flutter 的 SettingsStore 同一套键名与语义。
 *
 * 底层是 AppStorage（进程内存），不落盘——与原先写在 Index.ets
 * 里的那份实现完全相同，只是挪出来供多个模块共用（主题模块也要读它）。
 */
export class Prefs {
  static get(key: string, fallback: string): string {
    const raw = AppStorage.get<string>(`hb.${key}`);
    return raw === undefined ? fallback : raw;
  }

  static set(key: string, value: string): void {
    AppStorage.setOrCreate(`hb.${key}`, value);
  }
}
