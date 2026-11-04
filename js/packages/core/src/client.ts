import {DEFAULT_BASE_URL} from './environment.js';
import {send, ViaVeritasError} from './http.js';
import {parseKey, TKeyEnvironment, TKeyKind} from './keys.js';
import {defaultLifecycle, Lifecycle} from './lifecycle.js';
import {Logger, quietLogger} from './logger.js';
import {EventQueue, TQueuedEvent} from './queue.js';
import {defaultStorage, KeyValueStorage} from './storage.js';
import {SDK_VERSION} from './version.js';

/** What describes a device to the rules: the built-in ones (`platform`, `app_version`, `os_version`, `country`, `language`, `user_id`) and the app's own. */
export type TAttributes = Record<string, string | number | boolean | null>;

export interface ViaVeritasOptions {
    /** The app's key: a client key (`vvpk_…`) in an app or a page, a server key (`vvsk_…`) on a server. */
    key: string;
    /** The API to call; each channel's build has its own (`api.viaveritas.app` for a release). */
    baseUrl?: string;
    /** The device's id, when the app has its own; else a random one, kept in `storage`. */
    deviceId?: string;
    /** Who uses the device, once known: what a rollout by user counts. */
    userId?: string;
    /** What describes this device, sent with every evaluation and event. */
    attributes?: TAttributes;
    storage?: KeyValueStorage;
    lifecycle?: Lifecycle;
    fetch?: typeof fetch;
    /** Sent with every request: a native app's `x-app-package` or `x-ios-bundle-id`, which its key may be restricted to. */
    headers?: Record<string, string>;
    /** Events wait at most this long (ms, 10 s); 0 sends them only when `flushAt` wait or on `flush()`. */
    flushInterval?: number;
    /** Events are sent at once when this many wait (50). */
    flushAt?: number;
    /** A request gives up after this long (ms, 10 s). */
    timeout?: number;
    logger?: Logger;
}

const DEVICE_KEY = 'vv:device_id';

function randomId(): string {
    const crypto = globalThis.crypto as Crypto | undefined;
    if (crypto?.randomUUID) return crypto.randomUUID();
    const bytes = new Uint8Array(16);
    if (crypto?.getRandomValues) crypto.getRandomValues(bytes);
    else for (let i = 0; i < 16; i++) bytes[i] = Math.floor(Math.random() * 256);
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
 * One app's connection to ViaVeritas, shared by every feature package (`@viaveritas/experiments`, and what comes later):
 * its key, the device's id kept on the device, what describes the device, and one queue of events sent in batches.
 */
export class ViaVeritas {
    readonly key: string;
    readonly keyKind: TKeyKind;
    readonly environment: TKeyEnvironment;
    readonly baseUrl: string;
    readonly storage: KeyValueStorage;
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
                this.device = kept || randomId();
                if (!kept) await this.storage.set(DEVICE_KEY, this.device);
            } catch (error) {
                this.device = randomId();
                this.logger.warn('could not keep the device id', error);
            }
        }
        await this.queue.start();
    }

    /** Resolves once the device id and the events left from last time are read. */
    ready(): Promise<void> {
        return this.starting;
    }

    /** The device's id: the app's, or the one kept on the device (null until `ready()`). */
    get deviceId(): string | null {
        return this.device;
    }

    get userId(): string | null {
        return this.user;
    }

    get attributes(): Readonly<TAttributes> {
        return this.attrs;
    }

    /** Who uses the device from now on (null when they sign out). Feature packages read their values again. */
    setUserId(userId: string | null) {
        this.user = userId;
        this.emit();
    }

    /** Changes what describes the device: a key given null is left out. Feature packages read their values again. */
    setAttributes(patch: TAttributes) {
        const next = {...this.attrs, ...patch};
        for (const [key, value] of Object.entries(patch)) if (value === null) delete next[key];
        this.attrs = next;
        this.emit();
    }

    /** The device as the rules see it: its attributes, its user and its id. */
    context(): TAttributes & {device_id: string} {
        return {...this.attrs, ...(this.user ? {user_id: this.user} : {}), device_id: this.device ?? ''};
    }

    private contextListeners = new Set<() => void>();

    /** Called when the user or the attributes change. */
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

    onForeground(listener: () => void) {
        const unsubscribe = this.lifecycle.onForeground(listener);
        this.unsubscribe.push(unsubscribe);
        return unsubscribe;
    }

    /** A request to the API with the key; a feature package's own route (`experiments/v1/evaluate`). */
    async request<T>(method: 'GET' | 'POST', path: string, options: {body?: unknown; etag?: string | null; keepalive?: boolean} = {}) {
        const headers = options.etag ? {...this.headers, 'if-none-match': `"${options.etag}"`} : this.headers;
        return send<T>(this.fetchImpl, {method, url: `${this.baseUrl}/${path.replace(/^\/+/, '')}`, headers, body: options.body, keepalive: options.keepalive, timeout: this.timeout});
    }

    /** An event for a route, sent with the next batch; it takes the device's id, user and when it happened unless given. */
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

    /** Sends every event waiting now. */
    async flush() {
        await this.starting;
        await this.queue.flush();
    }

    /** Sends what waits and stops: an app closing, a server shutting down. */
    async close() {
        if (this.closed) return;
        this.closed = true;
        this.unsubscribe.splice(0).forEach((it) => it());
        await this.starting;
        await this.queue.stop();
    }

    /** A storage key of this app's key, so two apps (or two environments) on one device never share their state. */
    storageKey(name: string) {
        return `vv:${this.key.slice(0, 14)}:${name}`;
    }
}

export {ViaVeritasError};
