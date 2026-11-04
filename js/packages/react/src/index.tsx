import {createContext, ReactNode, useCallback, useContext, useSyncExternalStore} from 'react';
import type {Experiments, TEvaluation, TFeatureValue, TTrackOptions} from '@viaveritasapp/sdk';

const ExperimentsContext = createContext<Experiments | null>(null);

/**
 * Puts an app's `Experiments` where {@link useFeature}, {@link useEvaluation} and {@link useTrack} find it: once, around
 * the app (web or React Native).
 *
 * Make the client and its `Experiments` once, outside any component, so a render never makes a second one.
 *
 * @param props - `experiments`, the app's `Experiments`; `children`, the app.
 * @returns The app, with the experiments in its context.
 * @example
 * ```tsx
 * import {Experiments, ViaVeritas} from '@viaveritasapp/sdk';
 * import {ViaVeritasProvider} from '@viaveritasapp/react';
 *
 * const experiments = new Experiments(new ViaVeritas({key: 'vvpk_live_…'}));
 *
 * export function App() {
 *     return (
 *         <ViaVeritasProvider experiments={experiments}>
 *             <Checkout />
 *         </ViaVeritasProvider>
 *     );
 * }
 * ```
 */
export function ViaVeritasProvider({experiments, children}: {experiments: Experiments; children: ReactNode}) {
    return <ExperimentsContext.Provider value={experiments}>{children}</ExperimentsContext.Provider>;
}

/**
 * The `Experiments` the nearest {@link ViaVeritasProvider} holds, for what the hooks don't cover (`identify`,
 * `refresh`). It doesn't re-render the component when values change; {@link useFeature} does.
 *
 * @returns The provider's `Experiments`.
 * @throws Error when no `ViaVeritasProvider` is above the component.
 * @example
 * ```tsx
 * const experiments = useExperiments();
 * const signIn = (user: User) => experiments.identify(user.id);
 * ```
 */
export function useExperiments(): Experiments {
    const experiments = useContext(ExperimentsContext);
    if (!experiments) throw new Error('ViaVeritas: useExperiments needs a <ViaVeritasProvider> above it');
    return experiments;
}

/** Re-renders when any value changes; the revision is what React compares. */
function useRevision(experiments: Experiments) {
    const subscribe = useCallback((notify: () => void) => experiments.onChange(notify), [experiments]);
    return useSyncExternalStore(subscribe, () => experiments.revision, () => experiments.revision);
}

/**
 * A feature's value for this device, read as the fallback's type (the fallback while it is missing or of another type),
 * kept current as values change. Reading a value an experiment gave reports the exposure, once per variant.
 *
 * The component re-renders whenever any value changes (a new read, a new user), and the hook answers at once with the
 * values held, never waiting for the API.
 *
 * @typeParam T - The fallback's type, and the answer's.
 * @param key - The feature's key, as the portal shows it.
 * @param fallback - What to answer while the value is missing or of another type: a boolean, text, a number, or any
 * JSON value.
 * @returns The feature's value, or `fallback`.
 * @throws Error when no `ViaVeritasProvider` is above the component.
 * @example
 * ```tsx
 * function Checkout() {
 *     const label = useFeature('button-label', 'Buy');
 *     const newCheckout = useFeature('new-checkout', false);
 *     return newCheckout ? <NewCheckout label={label} /> : <OldCheckout />;
 * }
 * ```
 */
export function useFeature<T extends TFeatureValue>(key: string, fallback: T): T {
    const experiments = useExperiments();
    useRevision(experiments);
    return experiments.get(key, fallback);
}

/**
 * How a feature was decided for this device (its reason, rule, experiment and variant), without reporting an exposure;
 * kept current as values change.
 *
 * @param key - The feature's key.
 * @returns The evaluation, or undefined before the first read or for a key the API didn't answer.
 * @throws Error when no `ViaVeritasProvider` is above the component.
 * @example
 * ```tsx
 * const evaluation = useEvaluation('button-label');
 * if (evaluation?.reason === 'experiment') console.log('variant', evaluation.variant);
 * ```
 */
export function useEvaluation(key: string): TEvaluation | undefined {
    const experiments = useExperiments();
    useRevision(experiments);
    return experiments.evaluation(key);
}

/**
 * A function that records an event the app's metrics count, as `Experiments.track` does. The function stays the same
 * from one render to the next.
 *
 * @returns `track(name, options)`: `name` 1 to 128 characters (it throws on any other), `options` its `amount` and
 * `properties`.
 * @throws Error when no `ViaVeritasProvider` is above the component.
 * @example
 * ```tsx
 * const track = useTrack();
 * return <button onClick={() => track('purchase', {amount: 24.9})}>Buy</button>;
 * ```
 */
export function useTrack(): (name: string, options?: TTrackOptions) => void {
    const experiments = useExperiments();
    return useCallback((name: string, options?: TTrackOptions) => experiments.track(name, options), [experiments]);
}
