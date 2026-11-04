type Unsubscribe = () => void;

/**
 * When the app comes back to the screen (values are read again) and leaves it (events are sent before the app may be
 * stopped).
 *
 * Passed in through {@link ViaVeritasOptions.lifecycle}, so the SDK depends on no platform. The browser's is
 * {@link browserLifecycle}, React Native's {@link appStateLifecycle}; an app on another platform writes its own.
 */
export interface Lifecycle {
    /**
     * Listens for the app coming back to the screen.
     *
     * @param listener - Called each time it comes back.
     * @returns A function that stops listening.
     */
    onForeground(listener: () => void): Unsubscribe;
    /**
     * Listens for the app leaving the screen, when it may be stopped.
     *
     * @param listener - Called each time it leaves.
     * @returns A function that stops listening.
     */
    onBackground(listener: () => void): Unsubscribe;
}

/**
 * Nothing comes or goes: a server.
 *
 * @returns A lifecycle that never calls its listeners.
 */
export const noLifecycle = (): Lifecycle => ({onForeground: () => () => {}, onBackground: () => () => {}});

/**
 * A page: shown again when it becomes visible, left when it is hidden or unloaded (`visibilitychange`, `pagehide`).
 *
 * @returns The page's lifecycle, or {@link noLifecycle} where there is no `document`.
 */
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
    /** Listens for the app's state changing (`active`, `background`, `inactive`). */
    addEventListener(type: 'change', listener: (state: string) => void): {remove(): void};
}

/**
 * A React Native app: `active` is coming back to the screen, `background` or `inactive` leaving it.
 *
 * @param appState - React Native's `AppState`.
 * @returns The app's lifecycle, for {@link ViaVeritasOptions.lifecycle}.
 * @example
 * ```ts
 * import {AppState} from 'react-native';
 *
 * const client = new ViaVeritas({key: 'vvpk_live_…', lifecycle: appStateLifecycle(AppState)});
 * ```
 */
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

/**
 * Comes and goes with the page in a browser, never elsewhere: what a client uses unless given its own.
 *
 * @returns {@link browserLifecycle} where there is a `document`, else {@link noLifecycle}.
 */
export const defaultLifecycle = (): Lifecycle => (typeof globalThis.document !== 'undefined' ? browserLifecycle() : noLifecycle());
