import {DEFAULT_BASE_URL} from './environment.js';
import {send, ViaVeritasError} from './http.js';
import {parseKey, TKeyEnvironment, TKeyKind} from './keys.js';
import {defaultLifecycle, Lifecycle} from './lifecycle.js';
import {Logger, quietLogger} from './logger.js';
import {EventQueue, TQueuedEvent} from './queue.js';
import {defaultStorage, KeyValueStorage} from './storage.js';
import {SDK_VERSION} from './version.js';

/**
 * What describes a device to the rules: a map of attribute names to text, a number, yes or no, or null.
 *
 * There are two kinds. The built-in ones are `device_id`, `user_id`, `platform`, `country`, `language`, `app_version`
 * and `os_version`: the SDK sets `device_id` and `user_id` itself, and in a browser `platform` (`web`) and `language`
 * too; for a client key the API fills `platform` and `country` when they are left out. Everything else, a built-in one
 * the SDK can't find (`app_version` in React Native) or the app's own (`plan`, `beta_tester`…), is known only when the
 * app sends it, through {@link ViaVeritasOptions.attributes} or {@link ViaVeritas.setAttributes}.
 *
 * Every attribute goes to the API with each evaluation. Events carry only `platform`, `app_version`, `os_version`,
 * `language` and `country`, never the app's own attributes.
 */
export type TAttributes = Record<string, string | number | boolean | null>;

/** How a {@link ViaVeritas} client is made: the app's key, and everything else optional. */
export interface ViaVeritasOptions {
    /**
     * The app's key, from the app's Keys tab in the ViaVeritas portal.
     *
     * A client key (`vvpk_live_…`, `vvpk_test_…`) goes in apps and pages and is public; a server key (`vvsk_live_…`,
     * `vvsk_test_…`) stays on servers and is secret. A `live` key serves one of the app's production environments, a
     * `test` key a development one.
     */
    key: string;
    /**
     * The host to call.
     *
     * @defaultValue {@link DEFAULT_BASE_URL}: the API of the channel this build was released on
     * (`https://edge.viaveritas.app` for a release).
     */
    baseUrl?: string;
    /**
     * The device's id, when the app has its own.
     *
     * @defaultValue a random UUID made on the first start and kept in {@link ViaVeritasOptions.storage}, the same for
     * every key on the device.
     */
    deviceId?: string;
    /** Who uses the device, once known: what a rollout or an experiment by user counts. Change it later with {@link ViaVeritas.setUserId}. */
    userId?: string;
    /**
     * What describes this device to the rules, beside what the SDK finds itself (see {@link TAttributes}). The app's
     * own override those found.
     *
     * @defaultValue `{}`
     */
    attributes?: TAttributes;
    /**
     * Where the device id, the last values and the events not sent yet are kept.
     *
     * @defaultValue {@link defaultStorage}: `localStorage` in a browser, memory elsewhere. Pass
     * `asyncStorage(AsyncStorage)` in React Native.
     */
    storage?: KeyValueStorage;
    /**
     * When the app comes back to the screen and leaves it.
     *
     * @defaultValue {@link defaultLifecycle}: the page's visibility in a browser, nothing elsewhere. Pass
     * `appStateLifecycle(AppState)` in React Native.
     */
    lifecycle?: Lifecycle;
    /**
     * The `fetch` requests are sent with.
     *
     * @defaultValue `globalThis.fetch`
     */
    fetch?: typeof fetch;
    /** Sent with every request: a native app's `x-app-package` or `x-ios-bundle-id`, which its key may be restricted to. */
    headers?: Record<string, string>;
    /**
     * Events wait at most this long before they are sent (ms); 0 sends them only when `flushAt` wait, when the app
     * leaves the screen, or on {@link ViaVeritas.flush}.
     *
     * @defaultValue `10_000` (10 s)
     */
    flushInterval?: number;
    /**
     * Events are sent at once when this many wait.
     *
     * @defaultValue `50`
     */
    flushAt?: number;
    /**
     * A request gives up after this long (ms).
     *
     * @defaultValue `10_000` (10 s)
     */
    timeout?: number;
    /**
     * Where the SDK says what went wrong.
     *
     * @defaultValue {@link quietLogger}: errors only, to the console. Pass `console` to see everything.
     */
    logger?: Logger;
}

const DEVICE_KEY = 'vv:device_id';

function randomId(logger: Logger): string {
    const crypto = globalThis.crypto as Crypto | undefined;
    if (crypto?.randomUUID) return crypto.randomUUID();
    const bytes = new Uint8Array(16);
    if (crypto?.getRandomValues) crypto.getRandomValues(bytes);
    else {
        logger.warn('no Web Crypto here: the device id is made with Math.random, which can be guessed; pass `deviceId`, or add `crypto.getRandomValues`');
        for (let i = 0; i < 16; i++) bytes[i] = Math.floor(Math.random() * 256);
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = [...bytes].map((it) => it.toString(16).padStart(2, '0')).join('');
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/** What a browser says of itself: the platform and its language, which the app's own attributes override. */
function detectedAttributes(): TAttributes {
    if (typeof globalThis.document === 'undefined') return {};
    const language = globalThis.navigator?.language;
    return {platform: 'web', ...(language ? {language} : {})};
}

/**
 * One app's connection to ViaVeritas, shared by every feature it uses ({@link Experiments}, and those to come): its key,
 * the device's id kept on the device, what describes the device, and one queue of events sent in batches.
 *
 * Make one per app and key, and hand it to each feature. Events are checked against what the API takes before they are
 * queued (one without a `device_id` of 1 to 255 characters, that can't be written as JSON, or over 32 KB is dropped and
 * logged; a `user_id` over 255 characters is left out), queued per route and sent in batches of at most 500 events and
 * 1 MB: every `flushInterval` (10 s), at once when `flushAt` (50) wait, and when the app leaves the screen (with
 * `keepalive` in a browser). They are kept in storage (at most 1000 events and 1 MB per route, none older than 7 days),
 * so a closed app sends them on its next start; past that, a new event is dropped, never one already waiting. A batch the
 * network or the server failed is tried again later (1 s doubling to a minute, or as the API's `Retry-After` says, an
 * hour at most). One the API refuses as malformed is split until the one event refused alone is dropped; one the server
 * fails three times running is split the same way, and the one event a split leaves is dropped only once other events
 * got through since the split began. Any other refusal drops the batch.
 *
 * Only the constructor throws. After it, failures are logged and the SDK goes on with what it holds.
 *
 * @example
 * ```ts
 * import {Experiments, ViaVeritas} from '@viaveritasapp/sdk';
 *
 * const client = new ViaVeritas({key: 'vvpk_live_…', attributes: {app_version: '2.3.0'}});
 * const flags = new Experiments(client);
 *
 * client.setUserId('u-42');            // a signed-in user; null on sign-out
 * client.setAttributes({plan: 'pro'}); // the app's own attribute; null removes one
 * await client.close();                // sends what waits
 * ```
 */
export class ViaVeritas {
    /** The app's key, trimmed. */
    readonly key: string;
    /** Whether {@link ViaVeritas.key} is a client key (`vvpk_`) or a server key (`vvsk_`). */
    readonly keyKind: TKeyKind;
    /** The kind of the app's environment the key serves: `production` for a `live` key, `development` for a `test` key. */
    readonly environment: TKeyEnvironment;
    /** The API every request goes to, without a trailing slash. */
    readonly baseUrl: string;
    /** Where the SDK keeps what outlives the process. */
    readonly storage: KeyValueStorage;
    /** Where the SDK says what went wrong. */
    readonly logger: Logger;
    private readonly fetchImpl: typeof fetch;
    private readonly headers: Record<string, string>;
    private readonly timeout: number;
    private readonly lifecycle: Lifecycle;
    private readonly queue: EventQueue;
    private readonly unsubscribe: (() => void)[] = [];
    private readonly starting: Promise<void>;
    private device: string | null;
    private user: string | null;
    private attrs: TAttributes;
    private closed = false;

    /**
     * Makes the app's connection and starts it: the device id is read from storage (or made and kept), and the events
     * the last run left unsent are taken back. Nothing waits for that; {@link ViaVeritas.ready} says when it is done.
     *
     * @param options - The app's key, and whatever differs from the defaults.
     * @throws Error when the key isn't an app key (`vvpk_` or `vvsk_`, then `live` or `test`, then the secret), or when
     * there is no `fetch` and none is given.
     */
    constructor(options: ViaVeritasOptions) {
        const parsed = parseKey(options.key);
        if (!parsed) throw new Error('ViaVeritas: the key should be an app key, `vvpk_…` or `vvsk_…`');
        this.key = options.key.trim();
        this.keyKind = parsed.kind;
        this.environment = parsed.environment;
        this.baseUrl = (options.baseUrl ?? DEFAULT_BASE_URL).replace(/\/+$/, '');
        this.storage = options.storage ?? defaultStorage();
        this.lifecycle = options.lifecycle ?? defaultLifecycle();
        this.logger = options.logger ?? quietLogger();
        this.timeout = options.timeout ?? 10_000;
        this.headers = {...options.headers, authorization: `Bearer ${this.key}`, 'x-viaveritas-sdk': `js/${SDK_VERSION}`};
        const fetchImpl = options.fetch ?? globalThis.fetch;
        if (!fetchImpl) throw new Error('ViaVeritas: no fetch here; pass one in `fetch`');
        this.fetchImpl = fetchImpl.bind(globalThis);
        this.device = options.deviceId ?? null;
        this.user = options.userId ?? null;
        this.attrs = {...detectedAttributes(), ...options.attributes};

        this.queue = new EventQueue({
            send: async (route, events, keepalive) => void (await this.request('POST', route, {body: {events}, keepalive})),
            storage: this.storage,
            storageKey: this.storageKey('events'),
            flushInterval: options.flushInterval ?? 10_000,
            flushAt: options.flushAt ?? 50,
            maxQueued: 1_000,
            logger: this.logger,
        });
        this.unsubscribe.push(this.lifecycle.onBackground(() => void this.queue.flush(true)));
        this.starting = this.start();
    }

    private async start() {
        if (!this.device) {
            try {
                const kept = await this.storage.get(DEVICE_KEY);
                this.device = kept || randomId(this.logger);
                if (!kept) await this.storage.set(DEVICE_KEY, this.device);
            } catch (error) {
                this.device = randomId(this.logger);
                this.logger.warn('could not keep the device id', error);
            }
        }
        await this.queue.start();
    }

    /**
     * Waits until the client has started: the device id is known and the events left from last time are read.
     *
     * Features wait for it themselves, so an app rarely needs it; {@link Experiments.ready} is what waits for values.
     *
     * @returns A promise that resolves once started. It never rejects: storage failing falls back to memory.
     */
    ready(): Promise<void> {
        return this.starting;
    }

    /**
     * The device's id: the app's own ({@link ViaVeritasOptions.deviceId}), or the random one kept on the device.
     *
     * @returns The id, or null until {@link ViaVeritas.ready} resolves when the SDK reads it from storage.
     */
    get deviceId(): string | null {
        return this.device;
    }

    /** Who uses the device, as last set; null when no one is signed in. */
    get userId(): string | null {
        return this.user;
    }

    /** What describes this device now: what the SDK found, with the app's own over it. */
    get attributes(): Readonly<TAttributes> {
        return this.attrs;
    }

    /**
     * Sets who uses the device from now on. Every feature reads its values again for them.
     *
     * This sends nothing by itself; {@link Experiments.identify} also tells the API who the user is.
     *
     * @param userId - The signed-in user's id, or null when they sign out.
     * @see {@link Experiments.identify}
     */
    setUserId(userId: string | null) {
        this.user = userId;
        this.emit();
    }

    /**
     * Changes what describes the device: the keys given are set, the others kept. Every feature reads its values again.
     *
     * This is how the app's own attributes (`plan`, `beta_tester`…) reach the rules: the SDK can't know them.
     *
     * @param patch - The attributes to set; a key given null is removed.
     * @example
     * ```ts
     * client.setAttributes({plan: 'pro', beta_tester: true});
     * client.setAttributes({beta_tester: null}); // removes it
     * ```
     */
    setAttributes(patch: TAttributes) {
        const next = {...this.attrs, ...patch};
        for (const [key, value] of Object.entries(patch)) if (value === null) delete next[key];
        this.attrs = next;
        this.emit();
    }

    /**
     * The device as the rules see it: what an evaluation sends.
     *
     * @returns The attributes, with `user_id` when a user is set, and `device_id` (empty until {@link ViaVeritas.ready}).
     */
    context(): TAttributes & {device_id: string} {
        return {...this.attrs, ...(this.user ? {user_id: this.user} : {}), device_id: this.device ?? ''};
    }

    private contextListeners = new Set<() => void>();

    /**
     * Listens for the user or the attributes changing: how a feature knows to read its values again.
     *
     * @param listener - Called after each {@link ViaVeritas.setUserId} and {@link ViaVeritas.setAttributes}; what it
     * throws is logged.
     * @returns A function that stops listening.
     */
    onContextChange(listener: () => void) {
        this.contextListeners.add(listener);
        return () => void this.contextListeners.delete(listener);
    }

    private emit() {
        for (const listener of this.contextListeners) {
            try {
                listener();
            } catch (error) {
                this.logger.error('a context listener failed', error);
            }
        }
    }

    /**
     * Listens for the app coming back to the screen, as the client's {@link Lifecycle} tells it.
     *
     * @param listener - Called each time the app comes back.
     * @returns A function that stops listening; {@link ViaVeritas.close} stops it too.
     */
    onForeground(listener: () => void) {
        const unsubscribe = this.lifecycle.onForeground(listener);
        this.unsubscribe.push(unsubscribe);
        return unsubscribe;
    }

    /**
     * Sends one request to the API with the app's key: how a feature calls its own routes. Apps don't need it.
     *
     * @param method - `GET` or `POST`.
     * @param path - The route under the base URL (`experiments/v1/evaluate`).
     * @param options - `body`, sent as JSON; `etag`, sent as `If-None-Match`; `keepalive`, for a request that must
     * outlive the page.
     * @returns The status, the parsed body (null for a `304` or an empty body) and the `ETag`.
     * @throws {@link ViaVeritasError} for any answer but a 2xx or a `304`, and for the network (status 0): a timeout
     * (`timeout` covers the answer's body too) or an answer over 10 MB. A `body` that can't be written as JSON throws
     * its own error, and nothing is sent.
     */
    async request<T>(method: 'GET' | 'POST', path: string, options: {body?: unknown; etag?: string | null; keepalive?: boolean} = {}) {
        const headers = options.etag ? {...this.headers, 'if-none-match': `"${options.etag}"`} : this.headers;
        return send<T>(this.fetchImpl, {method, url: `${this.baseUrl}/${path.replace(/^\/+/, '')}`, headers, body: options.body, keepalive: options.keepalive, timeout: this.timeout});
    }

    /**
     * Queues an event for a route, sent with the next batch: how a feature records its events. Apps use the feature's
     * own calls instead ({@link Experiments.track}).
     *
     * The event is stamped with the device's id, the user's id and the time, unless it carries its own. It is then
     * checked: one whose `device_id` isn't text of 1 to 255 characters, that can't be written as JSON, or over 32 KB is
     * dropped and logged, and a `user_id` that isn't text of 1 to 255 characters is left out. Nothing is queued after
     * {@link ViaVeritas.close}, nor past 1000 events or 1 MB waiting for the route.
     *
     * @param route - Where the batch goes (`experiments/v1/events`).
     * @param event - The event's fields, only those the route takes: the API refuses a batch with any other.
     */
    enqueue(route: string, event: TQueuedEvent) {
        if (this.closed) return;
        const ready = this.device ? Promise.resolve() : this.starting;
        void ready.then(() =>
            this.queue.push(route, {
                device_id: this.device ?? '',
                ...(this.user ? {user_id: this.user} : {}),
                timestamp: new Date().toISOString(),
                ...event,
            })
        );
    }

    /**
     * Sends every event waiting now, without waiting for the interval. Nothing is sent while a failed batch waits to be
     * tried again.
     *
     * @returns A promise that resolves once they are sent, or once a failure stops it (they stay queued for later). It
     * never rejects.
     */
    async flush() {
        await this.starting;
        await this.queue.flush();
    }

    /**
     * Sends what waits and stops: an app closing, a server shutting down. Events that can't be sent are kept for the
     * next start. Calling it again does nothing.
     *
     * Close each feature too ({@link Experiments.close}) to stop its own timers.
     *
     * @returns A promise that resolves once done. It never rejects.
     */
    async close() {
        if (this.closed) return;
        this.closed = true;
        this.unsubscribe.splice(0).forEach((it) => it());
        await this.starting;
        await this.queue.stop();
    }

    /**
     * A storage key of this app's key, so two apps (or two environments) on one device never share their state.
     *
     * @param name - What is kept (`events`, `experiments`).
     * @returns `vv:<the key's first 14 characters>:<name>`.
     */
    storageKey(name: string) {
        return `vv:${this.key.slice(0, 14)}:${name}`;
    }
}

export {ViaVeritasError};
