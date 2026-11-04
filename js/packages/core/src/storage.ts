/**
 * Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet. Sync or async, so
 * a browser's `localStorage` and React Native's `AsyncStorage` both fit.
 */
export interface KeyValueStorage {
    get(key: string): string | null | undefined | Promise<string | null | undefined>;
    set(key: string, value: string): void | Promise<void>;
    remove(key: string): void | Promise<void>;
}

/** Kept in memory only: a server, a test, or a browser that refuses storage. */
export function memoryStorage(): KeyValueStorage {
    const values = new Map<string, string>();
    return {
        get: (key) => values.get(key) ?? null,
        set: (key, value) => void values.set(key, value),
        remove: (key) => void values.delete(key),
    };
}

/** The browser's `localStorage`, falling back to memory where it throws (a private window, blocked site data). */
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
    getItem(key: string): Promise<string | null>;
    setItem(key: string, value: string): Promise<void>;
    removeItem(key: string): Promise<void>;
}

/** React Native's AsyncStorage (or any store with its three methods). */
export function asyncStorage(store: AsyncStorageLike): KeyValueStorage {
    return {get: (key) => store.getItem(key), set: (key, value) => store.setItem(key, value), remove: (key) => store.removeItem(key)};
}

/** `localStorage` in a browser, memory elsewhere. */
export const defaultStorage = (): KeyValueStorage => (typeof globalThis.document !== 'undefined' ? browserStorage() : memoryStorage());
