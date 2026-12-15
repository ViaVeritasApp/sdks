import type {ViaVeritas} from '../core/index.js';
import {canonicalJson, TEvaluation, TFeatureValue} from './engine/index.js';
import {EVENTS_ROUTE, eventDevice, exposureEvent, trackEvent, TTrackOptions} from './events.js';
import {Listeners} from './listeners.js';
import {within} from './within.js';
import {asBoolean, asJson, asNumber, asString, asTypeOf} from './values.js';

/** How often {@link Experiments} reads values again, and how long {@link Experiments.ready} waits. Every field is optional. */
export interface ExperimentsOptions {
    /**
     * Values are read again this often while the app is open (ms); 0 reads them only on start, on
     * {@link Experiments.refresh}, on coming back to the screen and when the user or the attributes change.
     *
     * @defaultValue `300_000` (5 minutes)
     */
    refreshInterval?: number;
    /**
     * Coming back to the screen reads the values again when they are older than this (ms).
     *
     * @defaultValue `60_000` (a minute)
     */
    foregroundAfter?: number;
    /**
     * {@link Experiments.ready} waits at most this long for the first read (ms), then resolves with the values kept
     * from last time.
     *
     * @defaultValue `3_000` (3 s)
     */
    readyTimeout?: number;
}

type TEvaluateResponse = {version: string; features: Record<string, TEvaluation>};
type TKept = {device_id: string; user_id?: string | null; version: string | null; features: Record<string, TEvaluation>};

// A read whose context changed before its answer came is made again, this many times at most.
const READ_TRIES = 5;

/**
 * Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
 * (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
 * a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
 *
 * On start, the values kept from the last run (when they were this device's and this user's) are served at once, then
 * read from the API. They are read again every `refreshInterval` (5 minutes), when the app comes back to the screen and
 * they are over `foregroundAfter` (a minute) old, when the user or the attributes change, and on
 * {@link Experiments.refresh}. A read that fails keeps the values held, and nothing it does throws. A read whose answer
 * comes after the user or the attributes changed is thrown away and made again, and a change of user drops the values
 * held at once (the getters answer their fallbacks) until the new user's are read.
 *
 * Use it in apps and pages; on a server, with a server key, use {@link LocalExperiments}.
 *
 * @example
 * ```ts
 * import {Experiments, ViaVeritas} from '@viaveritasapp/sdk';
 *
 * const client = new ViaVeritas({key: 'vvpk_live_…', attributes: {app_version: '2.3.0'}});
 * const flags = new Experiments(client);
 * await flags.ready(); // the first read, or 3 s with the values kept
 *
 * if (flags.getBoolean('new-checkout', false)) showNewCheckout();
 * const label = flags.getString('button-label', 'Buy');
 * flags.onChange((keys) => render());
 * flags.track('purchase', {amount: 24.9});
 * ```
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
    private generation = 0;
    private user: string | null = null;
    private readonly starting: Promise<void>;
    private readonly options: Required<ExperimentsOptions>;

    /**
     * Starts reading the device's values: the kept ones first, then the API's. Nothing waits for it;
     * {@link Experiments.ready} does.
     *
     * @param client - The app's connection, made with a client key (`vvpk_…`).
     * @param options - How often values are read again, and how long `ready()` waits.
     * @throws Error when the client's key is a server key: a server evaluates with {@link LocalExperiments}.
     */
    constructor(
        /** The app's connection this reads through, and whose events it queues. */
        readonly client: ViaVeritas,
        options: ExperimentsOptions = {},
    ) {
        if (client.keyKind !== 'client') throw new Error('ViaVeritas: `Experiments` takes a client key (`vvpk_…`); a server key evaluates with `LocalExperiments`');
        this.options = {refreshInterval: 5 * 60_000, foregroundAfter: 60_000, readyTimeout: 3_000, ...options};
        this.listeners = new Listeners(client.logger);
        this.starting = this.start();
    }

    private async start() {
        await this.client.ready();
        this.user = this.client.userId;
        await this.restore();
        this.cleanup.push(this.client.onContextChange(() => this.contextChanged()));
        this.cleanup.push(this.client.onForeground(() => Date.now() - this.readAt > this.options.foregroundAfter && void this.refresh()));
        if (this.options.refreshInterval > 0) {
            this.timer = setInterval(() => void this.refresh(), this.options.refreshInterval);
            (this.timer as {unref?: () => void}).unref?.();
        }
        await this.refresh();
    }

    /**
     * Waits for the first read from the API, at most `readyTimeout` (3 s).
     *
     * Calling it is optional: the getters answer at once, with the values kept from last time or the fallback. Wait for
     * it before reading a value that must not change on screen (a first page's layout).
     *
     * @returns A promise that resolves once the values are read, or after the timeout with those kept; it never rejects,
     * even when the read fails.
     * @example
     * ```ts
     * await flags.ready();
     * render(flags.getString('home-layout', 'grid'));
     * ```
     */
    ready(): Promise<void> {
        return within(this.starting, this.options.readyTimeout);
    }

    /**
     * Reads the values again now, without waiting for the interval. A call made while a read is under way shares it; when
     * the user or the attributes changed since that read began, it reads again before it resolves.
     *
     * @returns A promise that resolves once the read is done; it never rejects. On failure the values held stay, and the
     * failure is logged.
     */
    refresh(): Promise<void> {
        if (this.loading) return this.loading;
        this.loading = this.load().finally(() => (this.loading = null));
        return this.loading;
    }

    private async load() {
        for (let tries = 0; tries < READ_TRIES; tries++) {
            const generation = this.generation;
            const user = this.client.userId;
            let response;
            try {
                response = await this.client.request<TEvaluateResponse>('POST', 'experiments/v1/evaluate', {body: {context: this.client.context()}});
            } catch (error) {
                if (generation !== this.generation) continue;
                this.client.logger.warn('could not read the feature values; keeping those held', error);
                return;
            }
            if (generation !== this.generation) continue;
            if (!response.body) return;
            this.readAt = Date.now();
            this.apply(response.body.features, response.body.version);
            try {
                const kept: TKept = {device_id: this.client.deviceId ?? '', user_id: user, version: this.version, features: this.features};
                await this.client.storage.set(this.client.storageKey('experiments'), JSON.stringify(kept));
            } catch (error) {
                this.client.logger.warn('could not keep the feature values', error);
            }
            return;
        }
        this.client.logger.warn('the user or the attributes kept changing while the feature values were read; keeping those held');
    }

    private async restore() {
        try {
            const saved = await this.client.storage.get(this.client.storageKey('experiments'));
            const kept = saved ? (JSON.parse(saved) as TKept) : null;
            if (kept && kept.device_id === this.client.deviceId && (kept.user_id ?? null) === this.client.userId) this.apply(kept.features, kept.version ?? null);
        } catch (error) {
            this.client.logger.warn('could not read the values kept', error);
        }
    }

    private contextChanged() {
        this.generation += 1;
        if (this.client.userId !== this.user) {
            this.user = this.client.userId;
            this.apply({}, null);
        }
        void this.refresh();
    }

    private apply(features: Record<string, TEvaluation>, version: string | null) {
        const keys = new Set([...Object.keys(features), ...Object.keys(this.features)]);
        const changed = [...keys].filter((key) => canonicalJson(features[key]) !== canonicalJson(this.features[key]));
        this.features = features;
        this.version = version;
        this.listeners.emit(changed);
    }

    /**
     * How a feature was decided for this device, without reporting an exposure: for debugging, or to show which
     * variant a device is in.
     *
     * `reason` says why: `override` (a test device), `disabled` (the feature is off), `prerequisite` (another feature
     * it needs didn't match), `force`, `rollout` or `experiment` (the rule `rule_id` took the device), `default` (no rule
     * did), `quota` (the organization's monthly devices ran out: the default), or `unknown` (no such feature). An
     * experiment's also names `experiment_id` and `variant`.
     *
     * @param key - The feature's key.
     * @returns The evaluation, or undefined before the first read, or for a key the API didn't answer.
     * @see {@link Experiments.all}
     */
    evaluation(key: string): TEvaluation | undefined {
        return this.features[key];
    }

    /**
     * Every value held, by feature key, without reporting exposures.
     *
     * @returns A new object; empty before the first read.
     */
    all(): Record<string, TFeatureValue | null> {
        return Object.fromEntries(Object.entries(this.features).map(([key, it]) => [key, it.value]));
    }

    /** The version of the app's rules the values came from; null before the first read. */
    get rulesetVersion() {
        return this.version;
    }

    /** A number that goes up each time any value changes: what a UI library's store compares (`useSyncExternalStore`). */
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

    /**
     * A feature's value for this device as yes or no: a feature flag.
     *
     * Answers at once from the values held, never waiting for the API. When the value came from an experiment, the
     * first read of each variant reports an exposure (what the experiment's results count); reading it again doesn't.
     *
     * @param key - The feature's key, as the portal shows it.
     * @param fallback - What to answer when the value is missing (before the first read, an unknown key, null) or isn't
     * a boolean.
     * @returns The feature's value, or `fallback`.
     * @example
     * ```ts
     * if (flags.getBoolean('new-checkout', false)) showNewCheckout();
     * ```
     * @see {@link Experiments.evaluation} to read how it was decided without reporting anything.
     */
    getBoolean(key: string, fallback: boolean): boolean {
        return asBoolean(this.read(key), fallback);
    }

    /**
     * A feature's value for this device as text: remote config, a variant's label.
     *
     * Answers at once from the values held; an experiment's value reports its exposure once per variant, as
     * {@link Experiments.getBoolean} does.
     *
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing, null, or isn't text.
     * @returns The feature's value, or `fallback`.
     * @example
     * ```ts
     * button.textContent = flags.getString('button-label', 'Buy');
     * ```
     */
    getString(key: string, fallback: string): string {
        return asString(this.read(key), fallback);
    }

    /**
     * A feature's value for this device as a number: a limit, a price, a delay.
     *
     * Answers at once from the values held; an experiment's value reports its exposure once per variant, as
     * {@link Experiments.getBoolean} does.
     *
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing, null, or isn't a finite number.
     * @returns The feature's value, or `fallback`.
     * @example
     * ```ts
     * const freeShippingFrom = flags.getNumber('free-shipping-from', 50);
     * ```
     */
    getNumber(key: string, fallback: number): number {
        return asNumber(this.read(key), fallback);
    }

    /**
     * A feature's value for this device as any JSON value: an object, a list, or a scalar.
     *
     * The value isn't checked against `T`: whatever JSON the feature holds is answered as it is. Answers at once from the
     * values held; an experiment's value reports its exposure once per variant, as {@link Experiments.getBoolean} does.
     *
     * @typeParam T - The shape the app expects.
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing or null.
     * @returns The feature's value, or `fallback`.
     * @example
     * ```ts
     * const onboarding = flags.getJson('onboarding', {steps: 3, skippable: true});
     * ```
     */
    getJson<T extends TFeatureValue>(key: string, fallback: T): T {
        return asJson(this.read(key), fallback);
    }

    /**
     * A feature's value read as the fallback's type: {@link Experiments.getBoolean} for a boolean fallback,
     * {@link Experiments.getString} for text, {@link Experiments.getNumber} for a number, and
     * {@link Experiments.getJson} for anything else. What `useFeature` reads with.
     *
     * @typeParam T - The fallback's type, and the answer's.
     * @param key - The feature's key.
     * @param fallback - What to answer when the value is missing or of another type.
     * @returns The feature's value, or `fallback`.
     */
    get<T extends TFeatureValue>(key: string, fallback: T): T {
        return asTypeOf(this.read(key), fallback);
    }

    /**
     * Listens for values changing: after a read from the API, or the values kept from last time being restored.
     *
     * @param listener - Called with the keys whose values (or how they were decided) changed; what it throws is logged.
     * @returns A function that stops listening.
     * @example
     * ```ts
     * const stop = flags.onChange((keys) => {
     *     if (keys.includes('button-label')) render();
     * });
     * ```
     */
    onChange(listener: (changed: string[]) => void) {
        return this.listeners.add(listener);
    }

    /**
     * Records an event the app's metrics count (`purchase`, `signup`), sent with the next batch.
     *
     * The event carries the device's id, the user's id, the time, and the device's `platform`, `app_version`,
     * `os_version`, `language` and `country` (never the app's own attributes).
     *
     * @param name - The event's name, 1 to 128 characters, as the experiment's metrics name it.
     * @param options - `amount`, what Sum and Average metrics add up (only a finite number is sent); `properties`, the
     * first 50 of them sent.
     * @throws Error when `name` is empty or longer than 128 characters.
     * @example
     * ```ts
     * flags.track('purchase', {amount: 24.9, properties: {sku: 'A-1'}});
     * ```
     */
    track(name: string, options?: TTrackOptions) {
        this.client.enqueue(EVENTS_ROUTE, {...trackEvent(name, options), ...eventDevice(this.client.attributes)});
    }

    /**
     * Sets who uses the device from now on, and tells the API: the values are read again for them, and an `identify`
     * event links the device to the user.
     *
     * Call it when a user signs in, and with null when they sign out (the values are read again; no event is sent). A
     * change of user drops the values held at once, so the getters answer their fallbacks until the new user's arrive.
     *
     * @param userId - The signed-in user's id, or null.
     * @example
     * ```ts
     * flags.identify(user.id); // on sign-in
     * flags.identify(null);    // on sign-out
     * ```
     * @see {@link ViaVeritas.setUserId}, which sets the user without the event.
     */
    identify(userId: string | null) {
        this.client.setUserId(userId);
        if (userId) this.client.enqueue(EVENTS_ROUTE, {type: 'identify', user_id: userId, ...eventDevice(this.client.attributes)});
    }

    /**
     * Stops reading values: the interval, and listening to the client. The values held still answer, and the client
     * goes on ({@link ViaVeritas.close} sends what waits).
     */
    close() {
        if (this.timer) clearInterval(this.timer);
        this.timer = null;
        this.cleanup.splice(0).forEach((it) => it());
    }
}
