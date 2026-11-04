/**
 * Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet. Sync or async, so
 * a browser's `localStorage` and React Native's `AsyncStorage` both fit.
 *
 * Passed in through {@link ViaVeritasOptions.storage}. Its keys are the SDK's own (`vv:device_id`, and
 * `vv:<the key's first 14 characters>:<name>` for the rest), so it can share a store with the app. A storage that throws
 * never fails the SDK: what it couldn't keep is lost at the end of the process.
 */
export interface KeyValueStorage {
    /** The value kept under `key`, or null (or undefined) when there is none. */
    get(key: string): string | null | undefined | Promise<string | null | undefined>;
    /** Keeps `value` under `key`, replacing what was there. */
    set(key: string, value: string): void | Promise<void>;
    /** Forgets what is kept under `key`. */
    remove(key: string): void | Promise<void>;
}

/**
 * Kept in memory only: a server, a test, or a browser that refuses storage. Nothing outlives the process, so a new
 * device id is made on each start unless the app gives its own.
 *
 * @returns A new, empty storage.
 */
export function memoryStorage(): KeyValueStorage {
    const values = new Map<string, string>();
    return {
        get: (key) => values.get(key) ?? null,
        set: (key, value) => void values.set(key, value),
        remove: (key) => void values.delete(key),
    };
}

/**
 * The browser's `localStorage`, falling back to memory where it throws (a private window, blocked site data, a full
 * store).
 *
 * @returns A storage over `localStorage`.
 */
export function browserStorage(): KeyValueStorage {
    const fallback = memoryStorage();
    const local = () => {
        try {
            return globalThis.localStorage ?? null;
        } catch {
            return null;
        }
    };
    return {
        get: (key) => {
            try {
                return local()?.getItem(key) ?? fallback.get(key);
            } catch {
                return fallback.get(key);
            }
        },
        set: (key, value) => {
            try {
                if (local()) return local()!.setItem(key, value);
            } catch {
                // Full or refused: memory still has it for this session.
            }
            return fallback.set(key, value);
        },
        remove: (key) => {
            try {
                local()?.removeItem(key);
            } catch {
                // Nothing to do.
            }
            return fallback.remove(key);
        },
    };
}

/** What `@react-native-async-storage/async-storage` exposes; passed in, so the SDK needs no React Native dependency. */
export interface AsyncStorageLike {
    /** The value kept under `key`, or null. */
    getItem(key: string): Promise<string | null>;
    /** Keeps `value` under `key`. */
    setItem(key: string, value: string): Promise<void>;
    /** Forgets what is kept under `key`. */
    removeItem(key: string): Promise<void>;
}

/**
 * React Native's AsyncStorage (or any store with its three methods), so the device id, the values and the events
 * outlive the app's process.
 *
 * @param store - `AsyncStorage` from `@react-native-async-storage/async-storage`.
 * @returns A storage over it, for {@link ViaVeritasOptions.storage}.
 * @example
 * ```ts
 * import AsyncStorage from '@react-native-async-storage/async-storage';
 *
 * const client = new ViaVeritas({key: 'vvpk_live_…', storage: asyncStorage(AsyncStorage)});
 * ```
 */
export function asyncStorage(store: AsyncStorageLike): KeyValueStorage {
    return {get: (key) => store.getItem(key), set: (key, value) => store.setItem(key, value), remove: (key) => store.removeItem(key)};
}

/**
 * `localStorage` in a browser, memory elsewhere: what a client uses unless given its own.
 *
 * @returns {@link browserStorage} where there is a `document`, else {@link memoryStorage}.
 */
export const defaultStorage = (): KeyValueStorage => (typeof globalThis.document !== 'undefined' ? browserStorage() : memoryStorage());
