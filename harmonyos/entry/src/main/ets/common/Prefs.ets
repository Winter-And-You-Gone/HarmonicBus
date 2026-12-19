/**
 * 轻量配置存储：与 Flutter 的 SettingsStore 同一套键名与语义。
 *
 * 三层结构：磁盘（@kit.ArkData preferences）/ 进程缓存（AppStorage，`hb.`
 * 前缀键名不变，既有调用点与 UI 响应式都走它）/ 防抖写穿。此前底层是纯
 * AppStorage——设备名/群组/口令/勾选/档位每次冷启动全部回默认，与"按设备名
 * 持久化"的注释意图相反（2026-11-08 审查发现，M-54 验收）。
 *
 * init() 必须在 EntryAbility.onCreate 里同步调用：Index.ets 的 @State 初始化
 * 器在页面构造时就读 Prefs，异步加载会输给那次读取（同步读一个小 KV 文件，
 * 毫秒级，可接受）。init 失败退化为纯内存语义（与旧行为一致）。
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'HarmonicBus';
const STORE_NAME = 'harmonicbus_prefs';
/** 防抖窗口（ms）：群组名输入是逐键 set，不能每键一次磁盘 flush。 */
const FLUSH_DEBOUNCE_MS = 500;

/**
 * 已知键全集：回灌磁盘用。ArkTS 严格模式禁止 any 与按索引取字段
 * （arkts-no-any-unknown / arkts-no-props-by-index），不能 getAllSync 后
 * 泛型遍历——只能枚举显式键。新增持久化键时必须同步这里。
 */
const KNOWN_KEYS: string[] = [
  'deviceName', 'groupName', 'groupPassword', 'jitterMs',
  'manualHost', 'role', 'rxAcceptAll', 'rxSelectedSenders',
];

export class Prefs {
  private static store: preferences.Preferences | null = null;
  private static flushTimer: number = -1;

  static init(context: common.Context): void {
    try {
      const opts: preferences.Options = { name: STORE_NAME };
      Prefs.store = preferences.getPreferencesSync(context, opts);
      // 磁盘 → AppStorage 缓存：只回灌缓存里还不存在的键。冷启动路径上页面
      // 尚未构造、缓存全空，等价于全量灌入；万一某个键已被显式 set（进程内
      // 已定的值），不覆盖。
      for (const key of KNOWN_KEYS) {
        // 用 hasSync 区分「从未写入」与「用户显式写入空字符串」，避免默认非空项
        // 被清空后冷启动回弹回默认值。
        if (Prefs.store.hasSync(key) && AppStorage.get<string>(`hb.${key}`) === undefined) {
          const value = Prefs.store.getSync(key, '') as string;
          AppStorage.setOrCreate(`hb.${key}`, value);
        }
      }
    } catch (err) {
      hilog.error(0x0001, TAG, 'prefs init failed: %{public}s', JSON.stringify(err));
      Prefs.store = null;
    }
  }

  static get(key: string, fallback: string): string {
    const raw = AppStorage.get<string>(`hb.${key}`);
    return raw === undefined ? fallback : raw;
  }

  static set(key: string, value: string): void {
    AppStorage.setOrCreate(`hb.${key}`, value);
    const store = Prefs.store;
    if (store === null) {
      return; // init 失败/未调用：纯内存语义（与旧行为一致）
    }
    try {
      store.putSync(key, value);
    } catch (err) {
      hilog.error(0x0001, TAG, 'prefs put failed: %{public}s', JSON.stringify(err));
      return;
    }
    if (Prefs.flushTimer !== -1) {
      clearTimeout(Prefs.flushTimer);
    }
    Prefs.flushTimer = setTimeout(() => {
      Prefs.flushTimer = -1;
      const s = Prefs.store;
      if (s !== null) {
        s.flush().catch((err: Object) => {
          hilog.error(0x0001, TAG, 'prefs flush failed: %{public}s', JSON.stringify(err));
        });
      }
    }, FLUSH_DEBOUNCE_MS);
  }
}
