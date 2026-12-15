import type {TAttributes} from '../core/index.js';
import type {TFeatureValue} from './engine/index.js';

/** Where every experiments event goes. */
export const EVENTS_ROUTE = 'experiments/v1/events';

/** What a tracked event carries beside its name ({@link Experiments.track}, {@link LocalExperiments.track}). */
export type TTrackOptions = {
    /** What a Sum or an Average metric adds up: a price, a duration. Sent only when it is a finite number. */
    amount?: number;
    /**
     * Details of the event: the first 50 that the API takes, each a name of 1 to 64 characters and a value that is text
     * (up to 1024 characters), a finite number, yes or no, or null. Any other is left out.
     */
    properties?: Record<string, string | number | boolean | null>;
};

/**
 * The device's description an event carries, as the API's event takes it (`platform`, `app_version`, `os_version`,
 * `language`, `country`): only those, and only within their lengths, since the API refuses any other field.
 */
export function eventDevice(attributes: Readonly<TAttributes>) {
    const text = (key: string, max: number) => {
        const value = attributes[key];
        return typeof value === 'string' && value && value.length <= max ? {[key]: value} : {};
    };
    const country = attributes.country;
    return {
        ...text('platform', 32),
        ...text('app_version', 64),
        ...text('os_version', 64),
        ...text('language', 16),
        ...(typeof country === 'string' && /^[A-Za-z]{2}$/.test(country) ? {country: country.toUpperCase()} : {}),
    };
}

export const exposureEvent = (feature: string, evaluation: {value: TFeatureValue | null; rule_id?: string; experiment_id?: string; variant?: string}) => ({
    type: 'exposure',
    feature,
    value: evaluation.value,
    ...(evaluation.rule_id ? {rule_id: evaluation.rule_id} : {}),
    ...(evaluation.experiment_id ? {experiment_id: evaluation.experiment_id} : {}),
    ...(evaluation.variant ? {variant: evaluation.variant} : {}),
});

const MAX_PROPERTIES = 50;

function isProperty([name, value]: [string, unknown]) {
    if (!name || name.length > 64) return false;
    if (typeof value === 'string') return value.length <= 1024;
    if (typeof value === 'number') return Number.isFinite(value);
    return typeof value === 'boolean' || value === null;
}

export function trackEvent(name: string, options: TTrackOptions = {}) {
    if (typeof name !== 'string' || !name || name.length > 128) throw new Error('ViaVeritas: an event name is 1 to 128 characters');
    const properties = options.properties ? Object.fromEntries(Object.entries(options.properties).filter(isProperty).slice(0, MAX_PROPERTIES)) : undefined;
    return {
        type: 'track',
        name,
        ...(typeof options.amount === 'number' && Number.isFinite(options.amount) ? {amount: options.amount} : {}),
        ...(properties && Object.keys(properties).length ? {properties} : {}),
    };
}
