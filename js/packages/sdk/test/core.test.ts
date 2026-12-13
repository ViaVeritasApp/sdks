import assert from 'node:assert/strict';
import {test} from 'node:test';
import {Logger, memoryStorage, parseKey, TQueuedEvent, ViaVeritas, ViaVeritasError} from '../src/index.js';
import {send} from '../src/core/http.js';
import {EventQueue} from '../src/core/queue.js';
import {fakeFetch} from './fakeFetch.js';

const KEY = 'vvpk_live_abcdefghijklmnopqrstuvwxyz012345';

test('a key says its kind and environment', () => {
    assert.deepEqual(parseKey('vvpk_live_abc'), {kind: 'client', environment: 'production'});
    assert.deepEqual(parseKey('vvsk_test_abc'), {kind: 'server', environment: 'development'});
    assert.equal(parseKey('vvsk_dev_abc'), null);
    assert.equal(parseKey('vvsk_stg_abc'), null);
    assert.equal(parseKey('sk_live_abc'), null);
    assert.equal(parseKey('vvpk_prod_abc'), null);
    assert.throws(() => new ViaVeritas({key: 'nope', fetch: fakeFetch(() => ({status: 200})).impl}));
});

test('the device id is made once and kept', async () => {
    const storage = memoryStorage();
    const {impl} = fakeFetch(() => ({status: 202, body: {}}));
    const first = new ViaVeritas({key: KEY, storage, fetch: impl, flushInterval: 0});
    await first.ready();
    assert.match(first.deviceId!, /^[0-9a-f-]{36}$/);
    const second = new ViaVeritas({key: KEY, storage, fetch: impl, flushInterval: 0});
    await second.ready();
    assert.equal(second.deviceId, first.deviceId);
    const own = new ViaVeritas({key: KEY, storage, fetch: impl, deviceId: 'mine', flushInterval: 0});
    await own.ready();
    assert.equal(own.deviceId, 'mine');
    await Promise.all([first.close(), second.close(), own.close()]);
});

test('requests carry the key and the SDK', async () => {
    const {impl, seen} = fakeFetch(() => ({status: 200, body: {ok: true}, headers: {etag: '"v1"'}}));
    const client = new ViaVeritas({key: KEY, fetch: impl, baseUrl: 'https://api.example.test/', headers: {'x-app-package': 'com.shop'}, flushInterval: 0});
    const response = await client.request<{ok: boolean}>('GET', '/experiments/v1/config', {etag: 'v0'});
    assert.equal(seen[0].url, 'https://api.example.test/experiments/v1/config');
    assert.equal(seen[0].headers.authorization, `Bearer ${KEY}`);
    assert.equal(seen[0].headers['if-none-match'], '"v0"');
    assert.equal(seen[0].headers['x-app-package'], 'com.shop');
    assert.match(seen[0].headers['x-viaveritas-sdk'], /^js\//);
    assert.deepEqual(response, {status: 200, body: {ok: true}, etag: '"v1"'});
    await client.close();
});

test('a refusal rejects with its code; the network is retryable', async () => {
    const refused = new ViaVeritas({key: KEY, fetch: fakeFetch(() => ({status: 401, body: {status_code: 401, message: 'unknown app key', message_code: 'app.key-invalid'}})).impl, flushInterval: 0});
    await assert.rejects(refused.request('POST', 'experiments/v1/evaluate', {body: {}}), (error: ViaVeritasError) => error.code === 'app.key-invalid' && error.status === 401 && !error.retryable);
    const offline = new ViaVeritas({key: KEY, fetch: (async () => { throw new TypeError('offline'); }) as typeof fetch, flushInterval: 0});
    await assert.rejects(offline.request('GET', 'x'), (error: ViaVeritasError) => error.status === 0 && error.retryable);
    await Promise.all([refused.close(), offline.close()]);
});

test('events are batched with the device, kept through a failure, and sent later', async () => {
    const storage = memoryStorage();
    let up = false;
    const {impl, seen} = fakeFetch(() => (up ? {status: 202, body: {accepted: 1}} : {status: 503, body: {message: 'down'}}));
    const client = new ViaVeritas({key: KEY, storage, fetch: impl, flushInterval: 0, userId: 'u1'});
    await client.ready();
    client.enqueue('experiments/v1/events', {type: 'track', name: 'purchase'});
    client.enqueue('experiments/v1/events', {type: 'track', name: 'signup'});
    await new Promise((resolve) => setTimeout(resolve, 0));
    await client.flush();
    assert.equal(seen.length, 1);
    assert.equal(seen[0].body.events.length, 2);
    assert.equal(seen[0].body.events[0].device_id, client.deviceId);
    assert.equal(seen[0].body.events[0].user_id, 'u1');
    assert.ok(Date.parse(seen[0].body.events[0].timestamp));
    await client.close();

    // A new start sends what the last left.
    up = true;
    const next = new ViaVeritas({key: KEY, storage, fetch: impl, flushInterval: 0});
    await next.flush();
    assert.equal(seen.at(-1)!.body.events.length, 2);
    assert.equal(seen.at(-1)!.body.events[1].name, 'signup');
    await next.close();
});

test('a batch the API refuses is dropped', async () => {
    const {impl, seen} = fakeFetch(() => ({status: 400, body: {message: 'bad', message_code: 'validation'}}));
    const client = new ViaVeritas({key: KEY, fetch: impl, flushInterval: 0, logger: {debug() {}, warn() {}, error() {}}});
    await client.ready();
    client.enqueue('r', {type: 'track', name: 'x'});
    await new Promise((resolve) => setTimeout(resolve, 0));
    await client.flush();
    await client.flush();
    assert.equal(seen.length, 1);
    await client.close();
});

test('attributes change by patch, null removing one', async () => {
    const client = new ViaVeritas({key: KEY, fetch: fakeFetch(() => ({status: 200})).impl, attributes: {app_version: '1.2.0', plan: 'pro'}, flushInterval: 0});
    await client.ready();
    let told = 0;
    client.onContextChange(() => told++);
    client.setAttributes({plan: null, country: 'GR'});
    assert.deepEqual(client.context(), {app_version: '1.2.0', country: 'GR', device_id: client.deviceId});
    client.setUserId('u2');
    assert.equal(client.context().user_id, 'u2');
    assert.equal(told, 2);
    await client.close();
});

function recorder() {
    const said: {level: string; message: string}[] = [];
    const logger: Logger = {
        debug: () => {},
        warn: (message) => void said.push({level: 'warn', message}),
        error: (message) => void said.push({level: 'error', message}),
    };
    return {logger, said};
}

/** A queue over a `send` the test answers, every event of it named by `n`. */
function queue(answer: (events: TQueuedEvent[]) => void | Promise<void>, options: {maxQueued?: number; storage?: ReturnType<typeof memoryStorage>} = {}) {
    const {logger, said} = recorder();
    const sent: TQueuedEvent[][] = [];
    const delivered: unknown[] = [];
    const it = new EventQueue({
        send: async (_, events) => {
            sent.push(events);
            await answer(events);
            delivered.push(...events.map((event) => event.n));
        },
        storage: options.storage ?? memoryStorage(),
        storageKey: 'events',
        flushInterval: 0,
        flushAt: 10_000,
        maxQueued: options.maxQueued ?? 1_000,
        logger,
    });
    return {queue: it, sent, delivered, said};
}

const event = (n: unknown, extra: Record<string, unknown> = {}): TQueuedEvent => ({type: 'track', name: 'x', device_id: 'd1', n, ...extra});
const refuse = (status: number, retryAfter: number | null = null) => {
    throw new ViaVeritasError(`HTTP ${status}`, status, null, retryAfter);
};

test('an event the API would refuse is dropped before it is queued', async () => {
    const {queue: q, sent, said} = queue(() => {});
    q.push('r', event(1, {device_id: ''}));
    q.push('r', event(2, {device_id: '   '}));
    q.push('r', event(3, {device_id: 'd'.repeat(256)}));
    q.push('r', event(4, {device_id: 42}));
    q.push('r', event(5, {amount: Infinity}));
    q.push('r', event(6, {properties: {big: 'x'.repeat(33 * 1024)}}));
    let deep: unknown = 1;
    for (let i = 0; i < 100_000; i++) deep = [deep];
    q.push('r', event(7, {value: deep}));
    q.push('r', event(8, {user_id: 'u'.repeat(256)}));
    q.push('r', event(9, {user_id: ''}));
    q.push('r', event(10, {user_id: 'u1', device_id: ` ${'d'.repeat(254)} `}));
    assert.equal(q.size, 3);
    assert.equal(said.filter((it) => it.level === 'warn').length, 7);
    await q.flush();
    assert.deepEqual(sent[0].map((it) => it.n), [8, 9, 10]);
    assert.equal('user_id' in sent[0][0], false, 'a user_id over 255 is left out');
    assert.equal('user_id' in sent[0][1], false, 'an empty user_id is left out');
    assert.equal(sent[0][2].user_id, 'u1');
});

test('a full route drops the new event, once told, and keeps those waiting', async () => {
    const {queue: q, sent, said} = queue(() => {}, {maxQueued: 3});
    for (let n = 1; n <= 6; n++) q.push('r', event(n));
    assert.equal(q.size, 3);
    assert.equal(said.length, 1, 'one warning while it stays full');
    await q.flush();
    assert.deepEqual(sent[0].map((it) => it.n), [1, 2, 3]);
    q.push('r', event(7));
    q.push('r', event(8));
    await q.flush();
    assert.deepEqual(sent[1].map((it) => it.n), [7, 8]);
});

test('a route holds 1 MB of events, and a batch is 1 MB at most', async () => {
    const {queue: q, sent} = queue(() => {});
    for (let n = 0; n < 60; n++) q.push('r', event(n, {properties: {pad: 'x'.repeat(1000)}, value: 'y'.repeat(20_000)}));
    const held = q.size;
    assert.ok(held < 60 && held >= 45, `held ${held}`);
    await q.flush();
    for (const batch of sent) assert.ok(Buffer.byteLength(JSON.stringify({events: batch})) <= 1_000_000);
    assert.equal(sent.flat().length, held);
});

test('a batch stops before its body would pass 1 MB', async () => {
    const {queue: q, sent} = queue(() => {});
    const base = JSON.stringify(event('00', {value: ''})).length;
    for (let n = 0; n < 51; n++) q.push('r', event(String(n).padStart(2, '0'), {value: 'y'.repeat(20_000 - base)}));
    assert.equal(q.size, 50, '50 events of 20,000 bytes fill the route');
    await q.flush();
    assert.deepEqual(sent.map((it) => it.length), [49, 1]);
});

test('no event waiting is lost when the route fills while a batch is sent', async () => {
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    const {queue: q, sent} = queue(async (events) => {
        if (events[0].n === 1) await gate;
    }, {maxQueued: 5});
    for (let n = 1; n <= 3; n++) q.push('r', event(n));
    const flushing = q.flush();
    await new Promise((resolve) => setTimeout(resolve, 0));
    for (let n = 4; n <= 8; n++) q.push('r', event(n));
    release();
    await flushing;
    await q.flush();
    assert.deepEqual(sent.flat().map((it) => it.n), [1, 2, 3, 4, 5]);
    assert.equal(q.size, 0);
});

test('a 400 splits the batch until the one bad event is dropped alone', async () => {
    const {queue: q, sent, delivered, said} = queue((events) => {
        if (events.some((it) => it.n === 'bad')) refuse(400);
    });
    for (let n = 0; n < 700; n++) q.push('r', event(n === 321 ? 'bad' : n));
    await q.flush();
    assert.equal(q.size, 0);
    assert.equal(delivered.length, 699);
    assert.equal(delivered.includes('bad'), false);
    assert.ok(sent.length < 40, `${sent.length} requests`);
    assert.ok(sent.every((it) => it.length <= 500));
    assert.equal(said.filter((it) => it.level === 'error').length, 1);
});

test('a 413, or a batch that cannot be written, splits as a 400 does', async () => {
    const big = queue((events) => {
        if (events.length > 2) refuse(413);
    });
    for (let n = 0; n < 5; n++) big.queue.push('r', event(n));
    await big.queue.flush();
    assert.deepEqual(big.delivered, [0, 1, 2, 3, 4]);

    const local = queue((events) => {
        if (events.some((it) => it.n === 'bad')) throw new TypeError('cannot be written');
    });
    for (let n = 0; n < 4; n++) local.queue.push('r', event(n === 2 ? 'bad' : n));
    await local.queue.flush();
    assert.deepEqual(local.delivered, [0, 1, 3]);
    assert.equal(local.queue.size, 0);
});

test('any other refusal drops the whole batch', async () => {
    const {queue: q, sent} = queue(() => refuse(401));
    q.push('r', event(1));
    q.push('r', event(2));
    await q.flush();
    assert.equal(sent.length, 1);
    assert.equal(q.size, 0);
});

test('a batch failing with 5xx three times running is split, and its last event dropped once others got through', async () => {
    const {queue: q, sent, delivered, said} = queue((events) => {
        if (events.some((it) => it.n === 'poison')) refuse(500);
    });
    for (const n of ['a', 'b', 'poison', 'c']) q.push('r', event(n));
    for (let i = 0; i < 3; i++) await q.flush(true);
    assert.deepEqual(sent.map((it) => it.length), [4, 4, 4]);
    await q.flush(true);
    assert.deepEqual(delivered, ['a', 'b'], 'the first half goes through');
    for (let i = 0; i < 2; i++) await q.flush(true);
    for (let i = 0; i < 3; i++) await q.flush(true);
    assert.equal(sent.at(-1)!.length, 1);
    await q.flush(true);
    assert.deepEqual(delivered, ['a', 'b', 'c']);
    assert.equal(q.size, 0);
    assert.ok(said.some((it) => it.level === 'error' && it.message.includes('dropped')));
});

test('a lone event failing with 5xx is kept while nothing gets through: the API is down', async () => {
    const {queue: q, sent} = queue(() => refuse(503));
    q.push('r', event('only'));
    for (let i = 0; i < 9; i++) await q.flush(true);
    assert.equal(sent.length, 9);
    assert.equal(q.size, 1);

    const two = queue(() => refuse(503));
    two.queue.push('r', event(1));
    two.queue.push('r', event(2));
    for (let i = 0; i < 12; i++) await two.queue.flush(true);
    assert.equal(two.queue.size, 2, 'split down to one, then kept');
    assert.deepEqual(two.sent.map((it) => it.length), [2, 2, 2, 1, 1, 1, 2, 2, 2, 1, 1, 1]);
});

test('a lone event failing with 5xx after an earlier batch went through is kept: no split left it', async () => {
    let down = false;
    const {queue: q, sent, delivered} = queue(() => {
        if (down) refuse(502);
    });
    q.push('r', event(1));
    await q.flush(true);
    assert.deepEqual(delivered, [1]);
    down = true;
    q.push('r', event(2));
    for (let i = 0; i < 9; i++) await q.flush(true);
    assert.equal(sent.length, 10);
    assert.equal(q.size, 1, 'kept through the outage');
    down = false;
    await q.flush(true);
    assert.deepEqual(delivered, [1, 2]);
});

test('a network failure, a 408 or a 429 waits, and is never split', async () => {
    let status = 0;
    const {queue: q, sent} = queue(() => refuse(status));
    q.push('r', event(1));
    q.push('r', event(2));
    for (status of [0, 408, 429, 0, 408, 429]) await q.flush(true);
    assert.ok(sent.every((it) => it.length === 2));
    assert.equal(q.size, 2);
    const before = sent.length;
    await q.flush();
    assert.equal(sent.length, before, 'nothing is sent while it waits');
});

test('events kept from last time are checked again, and only the oldest that fit are kept', async () => {
    const storage = memoryStorage();
    const old = new Date(Date.now() - 8 * 24 * 60 * 60 * 1000).toISOString();
    await storage.set('events', JSON.stringify({
        r: [event(1), event(2, {device_id: ''}), event(3, {timestamp: old}), event(4, {amount: 'x'.repeat(40_000)}), 'nope', null, event(5)],
        other: 'nope',
    }));
    const {queue: q, sent} = queue(() => {}, {storage, maxQueued: 1});
    await q.start();
    await q.flush();
    assert.deepEqual(sent.flat().map((it) => it.n), [1]);
});

test('a flush never rejects, and the queue keeps working after its send throws', async () => {
    let fail = true;
    const {queue: q, delivered} = queue(() => {
        if (fail) throw 'not even an error';
    });
    q.push('r', event(1));
    await q.flush();
    fail = false;
    q.push('r', event(2));
    await q.flush();
    assert.deepEqual(delivered, [2]);
});

test('the request timeout covers the answer, body included', async () => {
    const stalled = (async () => new Response(new ReadableStream({start: (controller) => controller.enqueue(new TextEncoder().encode('{"a"'))}), {status: 200})) as typeof fetch;
    await assert.rejects(send(stalled, {method: 'GET', url: 'https://x.test/', headers: {}, timeout: 50}), (error: ViaVeritasError) => error.status === 0 && error.retryable);
    const never = (() => new Promise<Response>(() => {})) as typeof fetch;
    await assert.rejects(send(never, {method: 'GET', url: 'https://x.test/', headers: {}, timeout: 50}), (error: ViaVeritasError) => error.status === 0);
});

test('an answer over 10 MB is not read', async () => {
    const chunk = new Uint8Array(1024 * 1024).fill(32);
    let pulled = 0;
    const huge = (async () => new Response(new ReadableStream({pull: (controller) => void (pulled++ < 20 ? controller.enqueue(chunk) : controller.close())}), {status: 200})) as typeof fetch;
    await assert.rejects(send(huge, {method: 'GET', url: 'https://x.test/', headers: {}, timeout: 5_000}), (error: ViaVeritasError) => error.status === 0);
    assert.ok(pulled <= 12, `read ${pulled} MB`);
    const declared = (async () => new Response('{}', {status: 200, headers: {'content-length': String(11 * 1024 * 1024)}})) as typeof fetch;
    await assert.rejects(send(declared, {method: 'GET', url: 'https://x.test/', headers: {}, timeout: 5_000}), (error: ViaVeritasError) => error.status === 0);
});

test('Retry-After is a finite number of seconds above 0, an hour at most', async () => {
    const after = async (value: string) => {
        const {impl} = fakeFetch(() => ({status: 429, body: {}, headers: {'retry-after': value}}));
        return send(impl, {method: 'GET', url: 'https://x.test/', headers: {}, timeout: 5_000}).catch((error: ViaVeritasError) => error.retryAfter);
    };
    assert.equal(await after('2'), 2_000);
    assert.equal(await after('999999'), 3_600_000);
    assert.equal(await after('Infinity'), null);
    assert.equal(await after('-5'), null);
    assert.equal(await after('soon'), null);
});

test('a body that cannot be written as JSON throws before anything is sent', async () => {
    const {impl, seen} = fakeFetch(() => ({status: 200}));
    await assert.rejects(send(impl, {method: 'POST', url: 'https://x.test/', headers: {}, body: {n: 1n}, timeout: 5_000}), (error: unknown) => !(error instanceof ViaVeritasError));
    assert.equal(seen.length, 0);
});

test('a device id made without Web Crypto says so', async () => {
    const crypto = Object.getOwnPropertyDescriptor(globalThis, 'crypto')!;
    Object.defineProperty(globalThis, 'crypto', {value: undefined, configurable: true});
    try {
        const {logger, said} = recorder();
        const client = new ViaVeritas({key: KEY, fetch: fakeFetch(() => ({status: 200})).impl, flushInterval: 0, logger});
        await client.ready();
        assert.match(client.deviceId!, /^[0-9a-f-]{36}$/);
        assert.ok(said.some((it) => it.level === 'warn' && it.message.includes('Math.random')));
        await client.close();
    } finally {
        Object.defineProperty(globalThis, 'crypto', crypto);
    }
});
