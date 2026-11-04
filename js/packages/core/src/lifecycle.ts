type Unsubscribe = () => void;

/**
 * When the app comes back to the screen (values are read again) and leaves it (events are sent before the app may be
 * stopped).
 */
export interface Lifecycle {
    onForeground(listener: () => void): Unsubscribe;
    onBackground(listener: () => void): Unsubscribe;
}

/** Nothing comes or goes: a server. */
export const noLifecycle = (): Lifecycle => ({onForeground: () => () => {}, onBackground: () => () => {}});

/** A page: shown again when it becomes visible, left when it is hidden or unloaded. */
export function browserLifecycle(): Lifecycle {
    const doc = globalThis.document;
    if (!doc) return noLifecycle();
    return {
        onForeground(listener) {
            const handler = () => doc.visibilityState === 'visible' && listener();
            doc.addEventListener('visibilitychange', handler);
            return () => doc.removeEventListener('visibilitychange', handler);
        },
        onBackground(listener) {
            const hidden = () => doc.visibilityState === 'hidden' && listener();
            doc.addEventListener('visibilitychange', hidden);
            globalThis.addEventListener?.('pagehide', listener);
            return () => {
                doc.removeEventListener('visibilitychange', hidden);
                globalThis.removeEventListener?.('pagehide', listener);
            };
        },
    };
}

/** What React Native's `AppState` exposes; passed in, so the SDK needs no React Native dependency. */
export interface AppStateLike {
    addEventListener(type: 'change', listener: (state: string) => void): {remove(): void};
}

/** A React Native app: active is the foreground, background or inactive leaving it. */
export function appStateLifecycle(appState: AppStateLike): Lifecycle {
    return {
        onForeground(listener) {
            const subscription = appState.addEventListener('change', (state) => state === 'active' && listener());
            return () => subscription.remove();
        },
        onBackground(listener) {
            const subscription = appState.addEventListener('change', (state) => state !== 'active' && listener());
            return () => subscription.remove();
        },
    };
}

/** Comes and goes with the page in a browser, never elsewhere. */
export const defaultLifecycle = (): Lifecycle => (typeof globalThis.document !== 'undefined' ? browserLifecycle() : noLifecycle());
