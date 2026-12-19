/**
 * Secret storage boundary for HarmonyOS.
 *
 * Currently `Prefs.ets` persists all keys (including `groupPassword`) in
 * `@kit.ArkData` preferences synchronously during `EntryAbility.onCreate`.
 * Migrating `groupPassword` to `@kit.AssetStoreKit` requires API 11+/12+
 * device signing and real-device verification, so this module defines the
 * minimal contract without changing runtime behavior or adding unverified
 * native dependencies.
 */

export const SECRET_KEYS: string[] = ['groupPassword'];

export function isSecretKey(key: string): boolean {
  return SECRET_KEYS.indexOf(key) >= 0;
}

export interface SecretBackend {
  read(key: string): string | undefined;
  write(key: string, value: string): void;
  remove(key: string): void;
}
