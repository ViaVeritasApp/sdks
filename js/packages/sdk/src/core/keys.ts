export type TKeyKind = 'client' | 'server';
/** The kind of the app's environment a key serves: `live` keys a production one, `test` keys a development one. */
export type TKeyEnvironment = 'development' | 'production';

const KINDS: Record<string, TKeyKind> = {vvpk: 'client', vvsk: 'server'};
const ENVIRONMENTS: Record<string, TKeyEnvironment> = {test: 'development', live: 'production'};

/**
 * What an app key says of itself: `vvpk_` a client key (public, ships in an app or a page), `vvsk_` a server key (kept on
 * servers), then the kind of the app's environment it serves (`live` production, `test` development; the key itself names
 * the exact environment to the API). Null for anything else.
 */
export function parseKey(key: string): {kind: TKeyKind; environment: TKeyEnvironment} | null {
    const [prefix, environment, secret] = key.trim().split('_');
    const kind = KINDS[prefix];
    const env = ENVIRONMENTS[environment];
    return kind && env && secret ? {kind, environment: env} : null;
}
