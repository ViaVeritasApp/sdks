import type {TAttributes, ViaVeritas} from '../core/index.js';
import {evaluateFeature, TEvaluation, TFeatureValue, TRuleset} from './engine/index.js';
import {EVENTS_ROUTE, eventDevice, exposureEvent, trackEvent, TTrackOptions} from './events.js';
import {Listeners} from './listeners.js';
import {within} from './within.js';
import {asBoolean, asJson, asNumber, asString, asTypeOf} from './values.js';

/** How often {@link LocalExperiments} asks for the rules again, and how long {@link LocalExperiments.ready} waits. Every field is optional. */
export interface LocalExperimentsOptions {
    /**
     * The ruleset is asked for again this often (ms), answered `304` while it hasn't changed; 0 asks only on start and
     * on {@link LocalExperiments.refresh}.
     *
     * @defaultValue `30_000` (30 s)
     */
    refreshInterval?: number;
    /**
     * {@link LocalExperiments.ready} waits at most this long for the first download (ms).
     *
     * @defaultValue `5_000` (5 s)
     */
    readyTimeout?: number;
}

/**
 * A device a server evaluates for: its id, and every attribute the rules may read.
 *
 * Nothing is filled in for it: not the client's own attributes, not the API's `platform` or `country`. Give each device
 * what its rules target: `device_id` (required: what buckets it and counts it), `user_id`, `platform`, `country`,
 * `language`, `app_version`, `os_version` and the app's own.
 *
 * `device_id` must be an id the app's server issued or authenticated, never one a request makes up (see
 * {@link LocalExperiments}).
 */
export type TDeviceContext = TAttributes & {device_id: string};

type TConfigResponse = {version: string; ruleset: TRuleset};

// Devices told to the API today, so each counts once toward the month's devices; forgotten past this many.
const SEEN_MAX = 50_000;
const MAX_ID = 255;

const isId = (value: unknown, trim: boolean) => {
    if (typeof value !== 'string') return false;
    const length = (trim ? value.trim() : value).length;
    return length >= 1 && length <= MAX_ID;
};

/**
 * Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
 * unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
 * told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
 *
 * Every call takes the device it is for ({@link TDeviceContext}), so one instance serves every device. Reading a value
 * counts the device (one `identify` event per device a UTC day) and reports an experiment's exposure once per device,
 * feature, experiment and variant. Before the first download every getter answers its fallback. Never ship a server key
 * in an app.
 *
 * A device's `device_id` must be an id the server issued or authenticated (a signed-in account's, a session's the server
 * made), never one taken as a request sends it: every new id counts toward the organization's monthly devices. A
 * context whose `device_id` isn't text of 1 to 255 characters is evaluated, but not counted, and nothing is sent for it.
 *
 * @example
 * ```ts
 * import {LocalExperiments, ViaVeritas} from '@viaveritasapp/sdk';
 *
 * const client = new ViaVeritas({key: process.env.VIAVERITAS_SERVER_KEY!});
 * const flags = new LocalExperiments(client);
 * await flags.ready();
 *
 * const device = {device_id: session.deviceId, user_id: user.id, country: 'GR', plan: user.plan}; // an id the server issued
 * if (flags.getBoolean('new-checkout', false, device)) renderNewCheckout();
 * flags.track(device, 'purchase', {amount: 24.9});
 * ```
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

    /**
     * Starts downloading the app's rules. Nothing waits for it; {@link LocalExperiments.ready} does.
     *
     * @param client - The app's connection, made with a server key (`vvsk_…`).
     * @param options - How often the rules are asked for again, and how long `ready()` waits.
     * @throws Error when the client's key is a client key: an app or a page reads its values with {@link Experiments}.
     */
    constructor(
        /** The app's connection this downloads through, and whose events it queues. */
        readonly client: ViaVeritas,
        options: LocalExperimentsOptions = {},
    ) {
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

    /**
     * Waits for the first download of the rules, at most `readyTimeout` (5 s). Until it lands, every getter answers its
     * fallback, so wait for it before serving.
     *
     * @returns A promise that resolves once the rules are held, or after the timeout; it never rejects, even when the
     * download fails.
     * @example
     * ```ts
     * const flags = new LocalExperiments(client);
     * await flags.ready();
     * server.listen(8080);
     * ```
     */
    ready(): Promise<void> {
        return within(this.starting, this.options.readyTimeout);
    }

    /**
     * Asks for the rules again now, without waiting for the interval. A call made while a download is under way shares
     * it.
     *
     * @returns A promise that resolves once done; it never rejects. On failure, or a ruleset format this SDK doesn't know,
     * the rules held stay.
     */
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

    /** The rules held and their version; null before the first download. */
    get current() {
        return this.ruleset ? {version: this.version!, ruleset: this.ruleset} : null;
    }

    /** A number that goes up each time new rules arrive. */
    get revision() {
        return this.listeners.revision;
    }

    /**
     * How a feature is decided for a device, without counting the device or reporting an exposure: for debugging, or to
     * show which variant a device is in. See {@link Experiments.evaluation} for what each `reason` means.
     *
     * @param key - The feature's key.
     * @param context - The device.
     * @returns The evaluation; `{value: null, reason: 'unknown'}` before the rules are held or for an unknown key.
     */
    evaluate(key: string, context: TDeviceContext): TEvaluation {
        if (!this.ruleset) return {value: null, reason: 'unknown'};
        return evaluateFeature(this.ruleset, key, context);
    }

    private read(key: string, context: TDeviceContext) {
        const evaluation = this.evaluate(key, context);
        if (!isId(context.device_id, true)) return evaluation.value;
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
        return {device_id: context.device_id, ...(isId(user, false) ? {user_id: user} : {}), ...eventDevice(context)};
    }

    /**
     * A feature's value for a device as yes or no: a feature flag, evaluated here with the rules held.
     *
     * Reading counts the device (an `identify` event the first time it is seen each UTC day) and, when the value came
     * from an experiment, reports the exposure once per device, feature, experiment and variant.
     *
     * @param key - The feature's key, as the portal shows it.
     * @param fallback - What to answer when the value is missing (before the first download, an unknown key, null) or
     * isn't a boolean.
     * @param context - The device it is for.
     * @returns The feature's value, or `fallback`.
     * @example
     * ```ts
     * if (flags.getBoolean('new-checkout', false, {device_id: deviceId, country: 'GR'})) renderNewCheckout();
     * ```
     * @see {@link LocalExperiments.evaluate} to read how it was decided without counting anything.
     */
    getBoolean(key: string, fallback: boolean, context: TDeviceContext): boolean {
        return asBoolean(this.read(key, context), fallback);
    }

    /**
     * A feature's value for a device as text. Counts the device and reports an experiment's exposure as
     * {@link LocalExperiments.getBoolean} does.
     *
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing, null, or isn't text.
     * @param context - The device it is for.
     * @returns The feature's value, or `fallback`.
     */
    getString(key: string, fallback: string, context: TDeviceContext): string {
        return asString(this.read(key, context), fallback);
    }

    /**
     * A feature's value for a device as a number. Counts the device and reports an experiment's exposure as
     * {@link LocalExperiments.getBoolean} does.
     *
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing, null, or isn't a finite number.
     * @param context - The device it is for.
     * @returns The feature's value, or `fallback`.
     */
    getNumber(key: string, fallback: number, context: TDeviceContext): number {
        return asNumber(this.read(key, context), fallback);
    }

    /**
     * A feature's value for a device as any JSON value, not checked against `T`. Counts the device and reports an
     * experiment's exposure as {@link LocalExperiments.getBoolean} does.
     *
     * @typeParam T - The shape the server expects.
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing or null.
     * @param context - The device it is for.
     * @returns The feature's value, or `fallback`.
     */
    getJson<T extends TFeatureValue>(key: string, fallback: T, context: TDeviceContext): T {
        return asJson(this.read(key, context), fallback);
    }

    /**
     * A feature's value for a device, read as the fallback's type (as {@link Experiments.get} does). Counts the device
     * and reports an experiment's exposure as {@link LocalExperiments.getBoolean} does.
     *
     * @typeParam T - The fallback's type, and the answer's.
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing or of another type.
     * @param context - The device it is for.
     * @returns The feature's value, or `fallback`.
     */
    get<T extends TFeatureValue>(key: string, fallback: T, context: TDeviceContext): T {
        return asTypeOf(this.read(key, context), fallback);
    }

    /**
     * Listens for new rules arriving.
     *
     * @param listener - Called with every feature's key, those before and after, since any device's value may have
     * changed; what it throws is logged.
     * @returns A function that stops listening.
     */
    onChange(listener: (changed: string[]) => void) {
        return this.listeners.add(listener);
    }

    /**
     * Records an event of a device that the app's metrics count (`purchase`, `signup`), sent with the next batch.
     *
     * @param context - The device it happened on; its `device_id`, `user_id`, `platform`, `app_version`, `os_version`,
     * `language` and `country` go with the event. One whose `device_id` isn't text of 1 to 255 characters sends nothing
     * (a warning is logged).
     * @param name - The event's name, 1 to 128 characters, as the experiment's metrics name it.
     * @param options - `amount`, what Sum and Average metrics add up; `properties`, the first 50 valid ones sent.
     * @throws Error when `name` is empty or longer than 128 characters.
     * @example
     * ```ts
     * flags.track({device_id: deviceId, user_id: user.id}, 'purchase', {amount: 24.9});
     * ```
     */
    track(context: TDeviceContext, name: string, options?: TTrackOptions) {
        const event = trackEvent(name, options);
        if (!isId(context?.device_id, true)) {
            this.client.logger.warn(`the event ${name} was dropped: its device_id is not text of 1 to 255 characters`);
            return;
        }
        this.client.enqueue(EVENTS_ROUTE, {...event, ...this.device(context)});
    }

    /** Stops asking for the rules again. The rules held still answer; {@link ViaVeritas.close} sends the events that wait. */
    close() {
        if (this.timer) clearInterval(this.timer);
        this.timer = null;
    }
}
