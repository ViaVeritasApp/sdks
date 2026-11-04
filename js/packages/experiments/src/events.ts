import type {TAttributes} from '@viaveritas/core';
import type {TFeatureValue} from './engine/index.js';

/** Where every event of this package goes. */
export const EVENTS_ROUTE = 'experiments/v1/events';

export type TTrackOptions = {
    /** What a Sum or an Average metric adds up: a price, a duration. */
    amount?: number;
    /** Up to 50, each text (≤ 1024 characters), a number, yes or no, or null. */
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
        ...(typeof country === 'string' && country.length === 2 ? {country: country.toUpperCase()} : {}),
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

export function trackEvent(name: string, options: TTrackOptions = {}) {
    if (!name || name.length > 128) throw new Error('ViaVeritas: an event name is 1 to 128 characters');
    const properties = options.properties ? Object.fromEntries(Object.entries(options.properties).slice(0, 50)) : undefined;
    return {
        type: 'track',
        name,
        ...(typeof options.amount === 'number' && Number.isFinite(options.amount) ? {amount: options.amount} : {}),
        ...(properties && Object.keys(properties).length ? {properties} : {}),
    };
}
