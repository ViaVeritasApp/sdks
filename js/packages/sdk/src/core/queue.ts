import type {KeyValueStorage} from './storage.js';
import {ViaVeritasError} from './http.js';
import type {Logger} from './logger.js';

/** An event as a route takes it: whatever fields it has, as JSON, with `timestamp` (ISO 8601) when it carries its own time. */
export type TQueuedEvent = Record<string, unknown> & {timestamp?: string};

const MAX_BATCH = 500;
const BACKOFF_FIRST = 1_000;
const BACKOFF_MAX = 60_000;
// The API dates anything older as it arrives; held longer, an event only misleads.
const OLDEST = 7 * 24 * 60 * 60 * 1000;

export interface EventQueueOptions {
    /** Sends one batch to its route; rejects with `ViaVeritasError`. */
    send(route: string, events: TQueuedEvent[], keepalive: boolean): Promise<void>;
    storage: KeyValueStorage;
    storageKey: string;
    /** Sent at least this often while events wait (ms). */
    flushInterval: number;
    /** Sent at once when this many wait. */
    flushAt: number;
    /** Held at most, per route; the oldest go first past it. */
    maxQueued: number;
    logger: Logger;
}

/**
 * Events waiting to be sent, per route: batched (500 a request at most), sent on an interval, when enough wait, and
 * when the app leaves the screen; kept in storage so a closed app sends them next time. A batch the network or the
 * server failed waits longer each time (1 s doubling to a minute, or the API's `Retry-After`); one the API refuses
 * (a bad key, a malformed event) is dropped, since sending it again would only be refused again.
 */
export class EventQueue {
    private queues = new Map<string, TQueuedEvent[]>();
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
            const parsed = saved ? (JSON.parse(saved) as Record<string, TQueuedEvent[]>) : {};
            const oldest = Date.now() - OLDEST;
            for (const [route, events] of Object.entries(parsed)) {
                const kept = (Array.isArray(events) ? events : []).filter((it) => !it.timestamp || Date.parse(it.timestamp) >= oldest);
                if (kept.length) this.queues.set(route, [...kept, ...(this.queues.get(route) ?? [])]);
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
        for (const it of this.queues.values()) total += it.length;
        return total;
    }

    push(route: string, event: TQueuedEvent) {
        const queue = this.queues.get(route) ?? [];
        queue.push(event);
        if (queue.length > this.options.maxQueued) queue.splice(0, queue.length - this.options.maxQueued);
        this.queues.set(route, queue);
        this.save();
        if (this.size >= this.options.flushAt) void this.flush();
    }

    /** Sends what waits, a batch at a time; resolves once done or stopped by a failure. `keepalive` for a page leaving. */
    flush(keepalive = false): Promise<void> {
        if (this.flushing) return this.flushing;
        if (!keepalive && Date.now() < this.notBefore) return Promise.resolve();
        this.flushing = this.drain(keepalive).finally(() => {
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

    private async drain(keepalive: boolean) {
        for (const [route, queue] of this.queues) {
            while (queue.length) {
                const batch = queue.slice(0, MAX_BATCH);
                try {
                    await this.options.send(route, batch, keepalive);
                    this.failures = 0;
                    this.notBefore = 0;
                } catch (error) {
                    const failure = error instanceof ViaVeritasError ? error : new ViaVeritasError(String(error), 0, null, null);
                    if (failure.retryable) {
                        this.failures += 1;
                        this.notBefore = Date.now() + (failure.retryAfter ?? Math.min(BACKOFF_MAX, BACKOFF_FIRST * 2 ** (this.failures - 1)));
                        this.options.logger.warn(`events not sent, trying again later: ${failure.message}`);
                        return;
                    }
                    this.options.logger.error(`events refused and dropped (${failure.code ?? failure.status}): ${failure.message}`);
                }
                queue.splice(0, batch.length);
            }
        }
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
            const waiting = Object.fromEntries([...this.queues].filter(([, it]) => it.length));
            if (Object.keys(waiting).length) await this.options.storage.set(this.options.storageKey, JSON.stringify(waiting));
            else await this.options.storage.remove(this.options.storageKey);
        } catch (error) {
            this.options.logger.warn('could not keep the events not sent yet', error);
        }
    }
}
