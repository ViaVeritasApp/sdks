import type {KeyValueStorage} from './storage.js';
import {ViaVeritasError} from './http.js';
import type {Logger} from './logger.js';

/** An event as a route takes it: whatever fields it has, as JSON, with `timestamp` (ISO 8601) when it carries its own time. */
export type TQueuedEvent = Record<string, unknown> & {timestamp?: string};

const MAX_BATCH = 500;
// The API's limits: a body of 1 MB, an event of 32 KB as JSON, ids of 255 characters.
const MAX_BODY_BYTES = 1_000_000;
const MAX_EVENT_BYTES = 32 * 1024;
const MAX_ID = 255;
const MAX_QUEUED_BYTES = 1_000_000;
// `{"events":[` and `]}`.
const BODY_FRAME_BYTES = 13;
const BACKOFF_FIRST = 1_000;
const BACKOFF_MAX = 60_000;
const SERVER_FAILURES_TO_SPLIT = 3;
// The API dates anything older as it arrives; held longer, an event only misleads.
const OLDEST = 7 * 24 * 60 * 60 * 1000;

export interface EventQueueOptions {
    /** Sends one batch to its route; rejects with `ViaVeritasError`, or any other error when the batch can't be written. */
    send(route: string, events: TQueuedEvent[], keepalive: boolean): Promise<void>;
    storage: KeyValueStorage;
    storageKey: string;
    /** Sent at least this often while events wait (ms). */
    flushInterval: number;
    /** Sent at once when this many wait. */
    flushAt: number;
    /** Held at most, per route; past it, a new event is dropped. */
    maxQueued: number;
    logger: Logger;
}

type TEntry = {event: TQueuedEvent; bytes: number};

type TRoute = {
    entries: TEntry[];
    bytes: number;
    /** The most events the next batch takes: halved while a batch is refused or keeps failing. */
    limit: number;
    /** 5xx answers in a row to the batch at the front. */
    serverFailures: number;
    /** Whether a batch was taken since the route started splitting on 5xx. */
    sentSinceSplit: boolean;
    /** Whether a full route was already told of, until there is room again. */
    full: boolean;
};

function utf8Bytes(text: string) {
    let bytes = 0;
    for (let i = 0; i < text.length; i++) {
        const code = text.charCodeAt(i);
        if (code < 0x80) bytes += 1;
        else if (code < 0x800) bytes += 2;
        else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length && (text.charCodeAt(i + 1) & 0xfc00) === 0xdc00) {
            bytes += 4;
            i++;
        } else bytes += 3;
    }
    return bytes;
}

const isId = (value: unknown, trim: boolean) => {
    if (typeof value !== 'string') return false;
    const length = (trim ? value.trim() : value).length;
    return length >= 1 && length <= MAX_ID;
};

/**
 * The event as the API takes it, with its size as JSON, or why it can't be sent: a `device_id` that isn't text of 1 to
 * 255 characters, a value JSON can't hold (a number that isn't finite included), or over 32 KB. A `user_id` that isn't
 * text of 1 to 255 characters is left out.
 */
export function checkEvent(event: TQueuedEvent): TEntry | string {
    if (!isId(event.device_id, true)) return 'its device_id is not text of 1 to 255 characters';
    let checked = event;
    if ('user_id' in event && !isId(event.user_id, false)) {
        const {user_id: _, ...rest} = event;
        checked = rest;
    }
    let json: string | undefined;
    try {
        json = JSON.stringify(checked, (_, value) => {
            if (typeof value === 'number' && !Number.isFinite(value)) throw new Error('a number that is not finite');
            return value;
        });
    } catch (error) {
        return `it can't be written as JSON (${(error as Error)?.message ?? error})`;
    }
    if (typeof json !== 'string') return "it can't be written as JSON";
    const bytes = utf8Bytes(json);
    if (bytes > MAX_EVENT_BYTES) return 'it is over 32 KB as JSON';
    return {event: checked, bytes};
}

/**
 * Events waiting to be sent, per route: batched (500 events and 1 MB a request at most), sent on an interval, when
 * enough wait, and when the app leaves the screen; kept in storage so a closed app sends them next time. A route holds at
 * most `maxQueued` events and 1 MB; past that a new event is dropped, never one already waiting.
 *
 * A batch the network or the server failed waits longer each time (1 s doubling to a minute, or the API's
 * `Retry-After`). One refused as malformed (400, 413) is split in halves and sent again at once, until the one event
 * refused alone is dropped; one the server fails three times running is split the same way, and the one event a split
 * leaves is dropped only once other events got through since the split began (else the API is taken to be down, and it
 * waits). Any other refusal (a bad key) drops the batch, since sending it again would only be refused again.
 */
export class EventQueue {
    private routes = new Map<string, TRoute>();
    private timer: ReturnType<typeof setInterval> | null = null;
    private flushing: Promise<void> | null = null;
    private failures = 0;
    private notBefore = 0;
    private saveTimer: ReturnType<typeof setTimeout> | null = null;

    constructor(private readonly options: EventQueueOptions) {}

    /** Takes back what the last run left unsent, and starts the interval. */
    async start() {
        try {
            const saved = await this.options.storage.get(this.options.storageKey);
            const parsed = saved ? (JSON.parse(saved) as Record<string, unknown> | null) : null;
            const oldest = Date.now() - OLDEST;
            for (const [route, events] of Object.entries(parsed ?? {})) {
                const kept: TEntry[] = [];
                for (const it of Array.isArray(events) ? events : []) {
                    if (!it || typeof it !== 'object' || Array.isArray(it)) continue;
                    const timestamp = (it as TQueuedEvent).timestamp;
                    if (timestamp !== undefined && !(Date.parse(String(timestamp)) >= oldest)) continue;
                    const entry = checkEvent(it as TQueuedEvent);
                    if (typeof entry !== 'string') kept.push(entry);
                }
                if (kept.length) this.restore(this.route(route), kept);
            }
        } catch (error) {
            this.options.logger.warn('could not read the events left unsent', error);
        }
        if (!this.timer && this.options.flushInterval > 0) {
            this.timer = setInterval(() => void this.flush(), this.options.flushInterval);
            (this.timer as {unref?: () => void}).unref?.();
        }
    }

    get size() {
        let total = 0;
        for (const it of this.routes.values()) total += it.entries.length;
        return total;
    }

    /** Queues an event, checked first: one the API wouldn't take, or one past a full route, is dropped and logged. */
    push(route: string, event: TQueuedEvent) {
        const entry = checkEvent(event);
        if (typeof entry === 'string') {
            this.options.logger.warn(`an event was dropped: ${entry}`);
            return;
        }
        const state = this.route(route);
        if (!this.fits(state, entry)) {
            if (!state.full) this.options.logger.warn(`the events waiting for ${route} are full; new ones are dropped until there is room`);
            state.full = true;
            return;
        }
        state.entries.push(entry);
        state.bytes += entry.bytes;
        this.save();
        if (this.size >= this.options.flushAt) void this.flush();
    }

    /** Sends what waits, a batch at a time; resolves once done or stopped by a failure, and never rejects. `keepalive` for a page leaving. */
    flush(keepalive = false): Promise<void> {
        if (this.flushing) return this.flushing;
        if (!keepalive && Date.now() < this.notBefore) return Promise.resolve();
        this.flushing = this.drain(keepalive)
            .catch((error) => this.options.logger.error('sending the events failed', error))
            .finally(() => {
                this.flushing = null;
                this.save();
            });
        return this.flushing;
    }

    async stop() {
        if (this.timer) clearInterval(this.timer);
        this.timer = null;
        await this.flush();
        await this.persist();
    }

    private route(route: string) {
        let state = this.routes.get(route);
        if (!state) {
            state = {entries: [], bytes: 0, limit: MAX_BATCH, serverFailures: 0, sentSinceSplit: false, full: false};
            this.routes.set(route, state);
        }
        return state;
    }

    private fits(state: TRoute, entry: TEntry) {
        return state.entries.length < this.options.maxQueued && state.bytes + entry.bytes <= MAX_QUEUED_BYTES;
    }

    private restore(state: TRoute, kept: TEntry[]) {
        const all = [...kept, ...state.entries];
        state.entries.length = 0;
        state.bytes = 0;
        for (const entry of all) {
            if (!this.fits(state, entry)) break;
            state.entries.push(entry);
            state.bytes += entry.bytes;
        }
    }

    private async drain(keepalive: boolean) {
        for (const [route, state] of this.routes) {
            while (state.entries.length) {
                const batch = this.nextBatch(state);
                let failure: ViaVeritasError | null = null;
                let unwritable = false;
                try {
                    await this.options.send(route, batch.map((it) => it.event), keepalive);
                } catch (error) {
                    unwritable = !(error instanceof ViaVeritasError);
                    failure = error instanceof ViaVeritasError ? error : new ViaVeritasError(`the batch can't be written: ${(error as Error)?.message ?? error}`, 0, null, null);
                }

                if (!failure) {
                    this.remove(state, batch);
                    this.failures = 0;
                    this.notBefore = 0;
                    state.serverFailures = 0;
                    state.sentSinceSplit = true;
                    if (!state.entries.length) state.limit = MAX_BATCH;
                    continue;
                }

                if (unwritable || failure.status === 400 || failure.status === 413) {
                    state.serverFailures = 0;
                    if (batch.length > 1) state.limit = Math.ceil(batch.length / 2);
                    else this.drop(state, batch, failure);
                    continue;
                }

                if (failure.retryable) {
                    this.failures += 1;
                    this.notBefore = Date.now() + (failure.retryAfter ?? Math.min(BACKOFF_MAX, BACKOFF_FIRST * 2 ** Math.min(this.failures - 1, 6)));
                    this.options.logger.warn(`events not sent, trying again later: ${failure.message}`);
                    if (failure.status >= 500) this.serverFailed(state, batch, failure);
                    return;
                }

                state.serverFailures = 0;
                this.drop(state, batch, failure);
            }
        }
    }

    private serverFailed(state: TRoute, batch: TEntry[], failure: ViaVeritasError) {
        state.serverFailures += 1;
        if (state.serverFailures < SERVER_FAILURES_TO_SPLIT) return;
        state.serverFailures = 0;
        if (batch.length > 1) {
            if (state.limit >= MAX_BATCH) state.sentSinceSplit = false;
            state.limit = Math.ceil(batch.length / 2);
        } else if (state.limit < MAX_BATCH && state.sentSinceSplit) {
            this.drop(state, batch, failure);
        } else {
            state.limit = MAX_BATCH;
        }
    }

    private nextBatch(state: TRoute) {
        const most = Math.min(MAX_BATCH, state.limit);
        let bytes = BODY_FRAME_BYTES;
        let count = 0;
        while (count < state.entries.length && count < most) {
            const next = bytes + state.entries[count].bytes + (count ? 1 : 0);
            if (count && next > MAX_BODY_BYTES) break;
            bytes = next;
            count++;
        }
        return state.entries.slice(0, count);
    }

    private drop(state: TRoute, batch: TEntry[], failure: ViaVeritasError) {
        const what = batch.length === 1 ? 'an event' : `${batch.length} events`;
        this.options.logger.error(`${what} refused and dropped (${failure.code ?? failure.status}): ${failure.message}`);
        this.remove(state, batch);
        state.limit = MAX_BATCH;
    }

    private remove(state: TRoute, batch: TEntry[]) {
        const sent = new Set(batch);
        const left = state.entries.filter((it) => !sent.has(it));
        state.entries.length = 0;
        state.entries.push(...left);
        state.bytes = left.reduce((total, it) => total + it.bytes, 0);
        state.full = false;
    }

    private save() {
        if (this.saveTimer) return;
        this.saveTimer = setTimeout(() => {
            this.saveTimer = null;
            void this.persist();
        }, 250);
        (this.saveTimer as {unref?: () => void}).unref?.();
    }

    private async persist() {
        if (this.saveTimer) clearTimeout(this.saveTimer);
        this.saveTimer = null;
        try {
            const waiting = Object.fromEntries([...this.routes].filter(([, it]) => it.entries.length).map(([route, it]) => [route, it.entries.map((entry) => entry.event)]));
            if (Object.keys(waiting).length) await this.options.storage.set(this.options.storageKey, JSON.stringify(waiting));
            else await this.options.storage.remove(this.options.storageKey);
        } catch (error) {
            this.options.logger.warn('could not keep the events not sent yet', error);
        }
    }
}
