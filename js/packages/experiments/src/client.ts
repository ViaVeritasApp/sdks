import type {ViaVeritas} from '@viaveritas/core';
import {canonicalJson, TEvaluation, TFeatureValue} from './engine/index.js';
import {EVENTS_ROUTE, eventDevice, exposureEvent, trackEvent, TTrackOptions} from './events.js';
import {Listeners} from './listeners.js';
import {within} from './within.js';
import {asBoolean, asJson, asNumber, asString, asTypeOf} from './values.js';

export interface ExperimentsOptions {
    /** Values are read again this often while the app is open (ms, 5 minutes); 0 only on `refresh()` and coming back. */
    refreshInterval?: number;
    /** Coming back to the screen reads them again when they are older than this (ms, a minute). */
    foregroundAfter?: number;
    /** `ready()` waits at most this long for the first read (ms, 3 s), then resolves with what was kept. */
    readyTimeout?: number;
}

type TEvaluateResponse = {version: string; features: Record<string, TEvaluation>};
type TKept = {device_id: string; version: string | null; features: Record<string, TEvaluation>};

/**
 * Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
 * (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
 * a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
 */
export class Experiments {
    private features: Record<string, TEvaluation> = {};
    private version: string | null = null;
    private readAt = 0;
    private readonly listeners: Listeners;
    private readonly exposed = new Set<string>();
    private readonly cleanup: (() => void)[] = [];
    private timer: ReturnType<typeof setInterval> | null = null;
    private loading: Promise<void> | null = null;
    private readonly starting: Promise<void>;
    private readonly options: Required<ExperimentsOptions>;

    constructor(readonly client: ViaVeritas, options: ExperimentsOptions = {}) {
        if (client.keyKind !== 'client') throw new Error('ViaVeritas: `Experiments` takes a client key (`vvpk_…`); a server key evaluates with `LocalExperiments`');
        this.options = {refreshInterval: 5 * 60_000, foregroundAfter: 60_000, readyTimeout: 3_000, ...options};
        this.listeners = new Listeners(client.logger);
        this.starting = this.start();
    }

    private async start() {
        await this.client.ready();
        await this.restore();
        this.cleanup.push(this.client.onContextChange(() => void this.refresh()));
        this.cleanup.push(this.client.onForeground(() => Date.now() - this.readAt > this.options.foregroundAfter && void this.refresh()));
        if (this.options.refreshInterval > 0) {
            this.timer = setInterval(() => void this.refresh(), this.options.refreshInterval);
            (this.timer as {unref?: () => void}).unref?.();
        }
        await this.refresh();
    }

    /** Resolves once the values are read from the API, or after `readyTimeout` with those kept from last time. */
    ready(): Promise<void> {
        return within(this.starting, this.options.readyTimeout);
    }

    /** Reads the values again now; on failure the ones held stay. */
    refresh(): Promise<void> {
        if (this.loading) return this.loading;
        this.loading = this.load().finally(() => (this.loading = null));
        return this.loading;
    }

    private async load() {
        try {
            const context = this.client.context();
            const response = await this.client.request<TEvaluateResponse>('POST', 'experiments/v1/evaluate', {body: {context}});
            if (!response.body) return;
            this.readAt = Date.now();
            this.apply(response.body.features, response.body.version);
            await this.client.storage.set(this.client.storageKey('experiments'), JSON.stringify({device_id: context.device_id, version: this.version, features: this.features} satisfies TKept));
        } catch (error) {
            this.client.logger.warn('could not read the feature values; keeping those held', error);
        }
    }

    private async restore() {
        try {
            const saved = await this.client.storage.get(this.client.storageKey('experiments'));
            const kept = saved ? (JSON.parse(saved) as TKept) : null;
            if (kept && kept.device_id === this.client.deviceId) this.apply(kept.features, kept.version ?? null);
        } catch (error) {
            this.client.logger.warn('could not read the values kept', error);
        }
    }

    private apply(features: Record<string, TEvaluation>, version: string | null) {
        const keys = new Set([...Object.keys(features), ...Object.keys(this.features)]);
        const changed = [...keys].filter((key) => canonicalJson(features[key]) !== canonicalJson(this.features[key]));
        this.features = features;
        this.version = version;
        this.listeners.emit(changed);
    }

    /** How a feature was decided for this device, without reporting an exposure; undefined before its first read. */
    evaluation(key: string): TEvaluation | undefined {
        return this.features[key];
    }

    /** Every value held, without reporting exposures. */
    all(): Record<string, TFeatureValue | null> {
        return Object.fromEntries(Object.entries(this.features).map(([key, it]) => [key, it.value]));
    }

    /** The ruleset version the values came from; null before the first read. */
    get rulesetVersion() {
        return this.version;
    }

    /** Goes up each time a value changes. */
    get revision() {
        return this.listeners.revision;
    }

    private read(key: string) {
        const evaluation = this.features[key];
        if (evaluation?.reason === 'experiment' && evaluation.experiment_id && evaluation.variant) {
            const seen = `${key}:${evaluation.experiment_id}:${evaluation.variant}`;
            if (!this.exposed.has(seen)) {
                this.exposed.add(seen);
                this.client.enqueue(EVENTS_ROUTE, {...exposureEvent(key, evaluation), ...eventDevice(this.client.attributes)});
            }
        }
        return evaluation?.value;
    }

    getBoolean(key: string, fallback: boolean): boolean {
        return asBoolean(this.read(key), fallback);
    }

    getString(key: string, fallback: string): string {
        return asString(this.read(key), fallback);
    }

    getNumber(key: string, fallback: number): number {
        return asNumber(this.read(key), fallback);
    }

    getJson<T extends TFeatureValue>(key: string, fallback: T): T {
        return asJson(this.read(key), fallback);
    }

    /** By the fallback's type. */
    get<T extends TFeatureValue>(key: string, fallback: T): T {
        return asTypeOf(this.read(key), fallback);
    }

    /** Called with the keys whose values changed. */
    onChange(listener: (changed: string[]) => void) {
        return this.listeners.add(listener);
    }

    /** An event the app's metrics count (`purchase`, with its amount). */
    track(name: string, options?: TTrackOptions) {
        this.client.enqueue(EVENTS_ROUTE, {...trackEvent(name, options), ...eventDevice(this.client.attributes)});
    }

    /** Who uses the device from now on: the values are read again for them, and the API is told. */
    identify(userId: string | null) {
        this.client.setUserId(userId);
        if (userId) this.client.enqueue(EVENTS_ROUTE, {type: 'identify', user_id: userId, ...eventDevice(this.client.attributes)});
    }

    /** Stops reading values; the client goes on (`client.close()` sends what waits). */
    close() {
        if (this.timer) clearInterval(this.timer);
        this.timer = null;
        this.cleanup.splice(0).forEach((it) => it());
    }
}
