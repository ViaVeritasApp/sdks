import type {TFeatureValue} from './engine/index.js';

/** A value read as a type: the fallback when it is missing or of another type. */
export const asBoolean = (value: TFeatureValue | null | undefined, fallback: boolean) => (typeof value === 'boolean' ? value : fallback);
export const asString = (value: TFeatureValue | null | undefined, fallback: string) => (typeof value === 'string' ? value : fallback);
export const asNumber = (value: TFeatureValue | null | undefined, fallback: number) => (typeof value === 'number' && Number.isFinite(value) ? value : fallback);
export const asJson = <T extends TFeatureValue>(value: TFeatureValue | null | undefined, fallback: T): T => (value === null || value === undefined ? fallback : (value as T));

/** By the fallback's type: what `useFeature` and `get` read with. */
export function asTypeOf<T extends TFeatureValue>(value: TFeatureValue | null | undefined, fallback: T): T {
    if (typeof fallback === 'boolean') return asBoolean(value, fallback) as T;
    if (typeof fallback === 'string') return asString(value, fallback) as T;
    if (typeof fallback === 'number') return asNumber(value, fallback) as T;
    return asJson(value, fallback);
}
