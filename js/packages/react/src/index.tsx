import {createContext, ReactNode, useCallback, useContext, useSyncExternalStore} from 'react';
import type {Experiments, TEvaluation, TFeatureValue, TTrackOptions} from '@viaveritas/experiments';

const ExperimentsContext = createContext<Experiments | null>(null);

/** Puts an app's `Experiments` where `useFeature` and `useTrack` find it: once, around the app (web or React Native). */
export function ViaVeritasProvider({experiments, children}: {experiments: Experiments; children: ReactNode}) {
    return <ExperimentsContext.Provider value={experiments}>{children}</ExperimentsContext.Provider>;
}

/** The `Experiments` the provider holds. */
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
 */
export function useFeature<T extends TFeatureValue>(key: string, fallback: T): T {
    const experiments = useExperiments();
    useRevision(experiments);
    return experiments.get(key, fallback);
}

/** How a feature was decided for this device (its reason, rule, experiment and variant), without reporting an exposure. */
export function useEvaluation(key: string): TEvaluation | undefined {
    const experiments = useExperiments();
    useRevision(experiments);
    return experiments.evaluation(key);
}

/** A function that records an event the app's metrics count. */
export function useTrack(): (name: string, options?: TTrackOptions) => void {
    const experiments = useExperiments();
    return useCallback((name: string, options?: TTrackOptions) => experiments.track(name, options), [experiments]);
}
