/**
 * The host each channel's builds talk to unless told otherwise: a `dev` build `edge-dev.`, an `rc` build `edge-staging.`.
 */
export const BASE_URLS = {
    development: 'https://edge-dev.viaveritas.app',
    staging: 'https://edge-staging.viaveritas.app',
    production: 'https://edge.viaveritas.app',
} as const;

/** A release channel: `development` (`x.y.z-dev.N` builds), `staging` (`x.y.z-rc.N`) or `production` (`x.y.z`). */
export type TChannel = keyof typeof BASE_URLS;

// Stamped by scripts/release.mjs at release: the branch the build came from.
/** The channel this build was released on; `production` in the source tree. */
export const CHANNEL: TChannel = 'development';

/** The API a client calls unless given {@link ViaVeritasOptions.baseUrl}: its channel's. */
export const DEFAULT_BASE_URL: string = BASE_URLS[CHANNEL];
