import type {TAttributes, ViaVeritas} from '../core/index.js';
import {evaluateFeature, TEvaluation, TFeatureValue, TRuleset} from './engine/index.js';
import {EVENTS_ROUTE, eventDevice, exposureEvent, trackEvent, TTrackOptions} from './events.js';
import {Listeners} from './listeners.js';
import {within} from './within.js';
import {asBoolean, asJson, asNumber, asString, asTypeOf} from './values.js';

export interface LocalExperimentsOptions {
    /** The ruleset is asked for again this often (ms, 30 s); answered 304 while it hasn't changed. */
    refreshInterval?: number;
    /** `ready()` waits at most this long for the first download (ms, 5 s). */
    readyTimeout?: number;
}

/** A device a server evaluates for: its id, and what describes it. */
export type TDeviceContext = TAttributes & {device_id: string};

type TConfigResponse = {version: string; ruleset: TRuleset};

// Devices told to the API today, so each counts once toward the month's devices; forgotten past this many.
const SEEN_MAX = 50_000;

/**
 * Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
 * unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
 * told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
 */
export class LocalExperiments {
    private ruleset: TRuleset | null = null;
    private version: string | null = null;
    private readonly listeners: Listeners;
    private readonly exposed = new Set<string>();
    private seen = new Set<string>();
    private seenDay = '';
    private timer: ReturnType<typeof setInterval> | null = null;
    private loading: Promise<void> | null = null;
    private readonly starting: Promise<void>;
    private readonly options: Required<LocalExperimentsOptions>;

    constructor(readonly client: ViaVeritas, options: LocalExperimentsOptions = {}) {
        if (client.keyKind !== 'server') throw new Error('ViaVeritas: `LocalExperiments` takes a server key (`vvsk_…`); never ship one in an app');
        this.options = {refreshInterval: 30_000, readyTimeout: 5_000, ...options};
        this.listeners = new Listeners(client.logger);
        this.starting = this.start();
    }

    private async start() {
        await this.client.ready();
        if (this.options.refreshInterval > 0) {
            this.timer = setInterval(() => void this.refresh(), this.options.refreshInterval);
            (this.timer as {unref?: () => void}).unref?.();
        }
        await this.refresh();
    }

    ready(): Promise<void> {
        return within(this.starting, this.options.readyTimeout);
    }

    /** Asks for the ruleset again now; on failure, or a format this SDK doesn't know, the one held stays. */
    refresh(): Promise<void> {
        if (this.loading) return this.loading;
        this.loading = this.load().finally(() => (this.loading = null));
        return this.loading;
    }

    private async load() {
        try {
            const response = await this.client.request<TConfigResponse>('GET', 'experiments/v1/config', {etag: this.version});
            if (response.status === 304 || !response.body) return;
            const next = response.body.ruleset;
            if (next?.format !== 2 || typeof next.features !== 'object' || next.features === null) return;
            const before = this.ruleset;
            this.ruleset = next;
            this.version = response.body.version;
            const keys = new Set([...Object.keys(before?.features ?? {}), ...Object.keys(this.ruleset.features)]);
            this.listeners.emit([...keys]);
        } catch (error) {
            this.client.logger.warn('could not download the ruleset; keeping the one held', error);
        }
    }

    /** The ruleset held, and its version (null before the first download). */
    get current() {
        return this.ruleset ? {version: this.version!, ruleset: this.ruleset} : null;
    }

    get revision() {
        return this.listeners.revision;
    }

    /** How a feature is decided for a device, without reporting anything; `unknown` before the ruleset is held. */
    evaluate(key: string, context: TDeviceContext): TEvaluation {
        if (!this.ruleset) return {value: null, reason: 'unknown'};
        return evaluateFeature(this.ruleset, key, context);
    }

    private read(key: string, context: TDeviceContext) {
        const evaluation = this.evaluate(key, context);
        this.count(context);
        if (evaluation.reason === 'experiment' && evaluation.experiment_id && evaluation.variant) {
            const seen = `${context.device_id}:${key}:${evaluation.experiment_id}:${evaluation.variant}`;
            if (!this.exposed.has(seen)) {
                if (this.exposed.size >= SEEN_MAX) this.exposed.clear();
                this.exposed.add(seen);
                this.client.enqueue(EVENTS_ROUTE, {...exposureEvent(key, evaluation), ...this.device(context)});
            }
        }
        return evaluation.value;
    }

    /** Tells the API of a device once a day: what counts it toward the month's devices. */
    private count(context: TDeviceContext) {
        const day = new Date().toISOString().slice(0, 10);
        if (day !== this.seenDay || this.seen.size >= SEEN_MAX) {
            this.seen = new Set();
            this.seenDay = day;
        }
        if (this.seen.has(context.device_id)) return;
        this.seen.add(context.device_id);
        this.client.enqueue(EVENTS_ROUTE, {type: 'identify', ...this.device(context)});
    }

    private device(context: TDeviceContext) {
        const user = context.user_id;
        return {device_id: context.device_id, ...(typeof user === 'string' && user ? {user_id: user} : {}), ...eventDevice(context)};
    }

    getBoolean(key: string, fallback: boolean, context: TDeviceContext): boolean {
        return asBoolean(this.read(key, context), fallback);
    }

    getString(key: string, fallback: string, context: TDeviceContext): string {
        return asString(this.read(key, context), fallback);
    }

    getNumber(key: string, fallback: number, context: TDeviceContext): number {
        return asNumber(this.read(key, context), fallback);
    }

    getJson<T extends TFeatureValue>(key: string, fallback: T, context: TDeviceContext): T {
        return asJson(this.read(key, context), fallback);
    }

    get<T extends TFeatureValue>(key: string, fallback: T, context: TDeviceContext): T {
        return asTypeOf(this.read(key, context), fallback);
    }

    /** Called with every feature's key when a new ruleset arrives. */
    onChange(listener: (changed: string[]) => void) {
        return this.listeners.add(listener);
    }

    /** An event of a device that the app's metrics count. */
    track(context: TDeviceContext, name: string, options?: TTrackOptions) {
        this.client.enqueue(EVENTS_ROUTE, {...trackEvent(name, options), ...this.device(context)});
    }

    close() {
        if (this.timer) clearInterval(this.timer);
        this.timer = null;
    }
}
