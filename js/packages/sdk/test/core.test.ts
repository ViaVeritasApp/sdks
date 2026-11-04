import assert from 'node:assert/strict';
import {test} from 'node:test';
import {memoryStorage, parseKey, ViaVeritas, ViaVeritasError} from '../src/index.js';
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
