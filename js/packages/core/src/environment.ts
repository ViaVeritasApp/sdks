/** The API each channel's builds talk to unless told otherwise: a `dev` build `api-dev.`, an `rc` build `api-staging.`. */
export const BASE_URLS = {
    development: 'https://api-dev.viaveritas.app',
    staging: 'https://api-staging.viaveritas.app',
    production: 'https://api.viaveritas.app',
} as const;

export type TChannel = keyof typeof BASE_URLS;

// Stamped by scripts/release.mjs at release: the branch the build came from.
export const CHANNEL: TChannel = 'production';

export const DEFAULT_BASE_URL: string = BASE_URLS[CHANNEL];
