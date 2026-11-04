import {murmur3} from './murmur3.js';

/** How rollouts are counted: hundredths of a percent, as buckets of 0–9999. */
export const COVERAGE_SCALE = 10_000;

/** Where an id falls for a salt, 0 to 9999: in a rollout of coverage `c` when below `c`. */
export function bucket(salt: string, id: string): number {
    return murmur3(`${salt}:${id}`) % COVERAGE_SCALE;
}
