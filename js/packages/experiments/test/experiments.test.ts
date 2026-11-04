import assert from 'node:assert/strict';
import {test} from 'node:test';
import {memoryStorage, ViaVeritas} from '@viaveritas/core';
import {Experiments, LocalExperiments, TRuleset} from '../src/index.js';

const CLIENT_KEY = 'vvpk_live_abcdefghijklmnopqrstuvwxyz012345';
const SERVER_KEY = 'vvsk_live_abcdefghijklmnopqrstuvwxyz0123456789abcd';
const EXPERIMENT = '11111111-1111-4111-8111-111111111111';
const RULE = '22222222-2222-4222-8222-222222222222';

type TSeen = {method: string; url: string; headers: Record<string, string>; body: any};

function api(handle: (request: TSeen) => {status: number; body?: unknown; headers?: Record<string, string>}) {
    const seen: TSeen[] = [];
    const impl = (async (url: string, init: RequestInit = {}) => {
        const request = {method: init.method ?? 'GET', url, headers: {...(init.headers as Record<string, string>)}, body: init.body ? JSON.parse(String(init.body)) : undefined};
        seen.push(request);
        const answer = handle(request);
        return new Response(answer.status === 304 || answer.body === undefined ? null : JSON.stringify(answer.body), {status: answer.status, headers: answer.headers});
    }) as typeof fetch;
    return {impl, seen, events: () => seen.filter((it) => it.url.endsWith('/events')).flatMap((it) => it.body.events)};
}

const evaluated = {
    version: 'v1',
    features: {
        'new-checkout': {value: true, reason: 'rollout', rule_id: RULE},
        'button-label': {value: 'Buy now', reason: 'experiment', rule_id: RULE, experiment_id: EXPERIMENT, variant: 'treatment'},
        limit: {value: 5, reason: 'default'},
        theme: {value: {dark: true}, reason: 'force', rule_id: RULE},
    },
};

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

test('a client key reads its values, typed, with fallbacks', async () => {
    const fake = api((it) => (it.url.endsWith('/evaluate') ? {status: 200, body: evaluated} : {status: 202, body: {}}));
    const client = new ViaVeritas({key: CLIENT_KEY, fetch: fake.impl, attributes: {app_version: '2.0.0', platform: 'android'}, flushInterval: 0});
    const flags = new Experiments(client, {refreshInterval: 0});
    await flags.ready();

    assert.deepEqual(fake.seen[0].body.context, {app_version: '2.0.0', platform: 'android', device_id: client.deviceId});
    assert.equal(flags.getBoolean('new-checkout', false), true);
    assert.equal(flags.getString('new-checkout', 'x'), 'x', 'a value of another type gives the fallback');
    assert.equal(flags.getNumber('limit', 1), 5);
    assert.deepEqual(flags.getJson('theme', {}), {dark: true});
    assert.equal(flags.getString('missing', 'fallback'), 'fallback');
    assert.equal(flags.get('limit', 0), 5);
    assert.equal(flags.rulesetVersion, 'v1');
    flags.close();
    await client.close();
});

test('an experiment value reports its exposure once, with only the fields the API takes', async () => {
    const fake = api((it) => (it.url.endsWith('/evaluate') ? {status: 200, body: evaluated} : {status: 202, body: {accepted: 1}}));
    const client = new ViaVeritas({key: CLIENT_KEY, fetch: fake.impl, attributes: {platform: 'ios', app_version: '3.1', plan: 'pro', country: 'gr'}, flushInterval: 0});
    const flags = new Experiments(client, {refreshInterval: 0});
    await flags.ready();
    flags.getString('button-label', 'Buy');
    flags.getString('button-label', 'Buy');
    flags.getBoolean('new-checkout', false);
    flags.track('purchase', {amount: 12.5, properties: {sku: 'a1'}});
    await tick();
    await client.flush();

    const events = fake.events();
    assert.equal(events.length, 2);
    const {timestamp, ...exposure} = events[0];
    assert.ok(Date.parse(timestamp));
    assert.deepEqual(exposure, {type: 'exposure', feature: 'button-label', value: 'Buy now', rule_id: RULE, experiment_id: EXPERIMENT, variant: 'treatment', device_id: client.deviceId, platform: 'ios', app_version: '3.1', country: 'GR'});
    assert.equal(events[1].type, 'track');
    assert.equal(events[1].name, 'purchase');
    assert.equal(events[1].amount, 12.5);
    assert.deepEqual(events[1].properties, {sku: 'a1'});
    assert.equal('plan' in events[1], false, 'custom attributes stay out of events');
    flags.close();
    await client.close();
});

test('values kept from last time are read at once, even offline', async () => {
    const storage = memoryStorage();
    const online = api(() => ({status: 200, body: evaluated}));
    const first = new ViaVeritas({key: CLIENT_KEY, storage, fetch: online.impl, flushInterval: 0});
    const flags = new Experiments(first, {refreshInterval: 0});
    await flags.ready();
    flags.close();
    await first.close();

    const offline = new ViaVeritas({key: CLIENT_KEY, storage, fetch: (async () => { throw new TypeError('offline'); }) as typeof fetch, flushInterval: 0, logger: {debug() {}, warn() {}, error() {}}});
    const again = new Experiments(offline, {refreshInterval: 0});
    await again.ready();
    assert.equal(again.getBoolean('new-checkout', false), true);
    again.close();
    await offline.close();
});

test('a change in the values is told to listeners, with the keys that changed', async () => {
    let label = 'Buy now';
    const fake = api(() => ({status: 200, body: {version: label, features: {...evaluated.features, 'button-label': {value: label, reason: 'force', rule_id: RULE}}}}));
    const client = new ViaVeritas({key: CLIENT_KEY, fetch: fake.impl, flushInterval: 0});
    const flags = new Experiments(client, {refreshInterval: 0});
    await flags.ready();
    const told: string[][] = [];
    flags.onChange((changed) => told.push(changed));
    label = 'Order';
    await flags.refresh();
    assert.deepEqual(told, [['button-label']]);
    client.setAttributes({plan: 'pro'});
    await tick();
    assert.equal(fake.seen.at(-1)!.body.context.plan, 'pro', 'a new attribute reads the values again');
    flags.close();
    await client.close();
});

test('each class takes its own kind of key', () => {
    const fetch = api(() => ({status: 200})).impl;
    assert.throws(() => new Experiments(new ViaVeritas({key: SERVER_KEY, fetch, flushInterval: 0})));
    assert.throws(() => new LocalExperiments(new ViaVeritas({key: CLIENT_KEY, fetch, flushInterval: 0})));
});

const ruleset: TRuleset = {
    format: 2,
    app_id: 'app',
    environment: {id: 'env', name: 'Production', kind: 'production'},
    attributes: {platform: 'string', app_version: 'version'},
    features: {
        'new-checkout': {
            type: 'boolean',
            default: false,
            enabled: true,
            prerequisites: [],
            rules: [{id: RULE, type: 'force', conditions: {attribute: 'app_version', operator: 'gte', value: '2.0'}, value: true}],
        },
    },
    segments: {},
    overrides: {},
    holdout: null,
};

test('a server key downloads the ruleset once, evaluates here, and counts each device once', async () => {
    const fake = api((it) => (it.url.endsWith('/config') ? (it.headers['if-none-match'] === '"r1"' ? {status: 304, headers: {etag: '"r1"'}} : {status: 200, body: {version: 'r1', ruleset}, headers: {etag: '"r1"'}}) : {status: 202, body: {}}));
    const client = new ViaVeritas({key: SERVER_KEY, fetch: fake.impl, flushInterval: 0});
    const local = new LocalExperiments(client, {refreshInterval: 0});
    await local.ready();
    await local.refresh();
    assert.equal(fake.seen.filter((it) => it.url.endsWith('/config')).length, 2);
    assert.equal(fake.seen[1].headers['if-none-match'], '"r1"');
    assert.equal(local.current?.version, 'r1', 'a 304 keeps the ruleset held');

    assert.equal(local.getBoolean('new-checkout', false, {device_id: 'd1', app_version: '2.1.0'}), true);
    assert.equal(local.getBoolean('new-checkout', false, {device_id: 'd1', app_version: '1.9'}), false);
    assert.equal(local.getBoolean('new-checkout', false, {device_id: 'd2'}), false);
    assert.equal(local.evaluate('missing', {device_id: 'd1'}).reason, 'unknown');
    await tick();
    await client.flush();
    assert.deepEqual(fake.events().map((it) => `${it.type}:${it.device_id}`), ['identify:d1', 'identify:d2']);
    local.close();
    await client.close();
});

test('a ruleset of a format this SDK does not know is refused, and the one held stays', async () => {
    let answer: unknown = {version: 'r0', ruleset: {...ruleset, format: 1}};
    const fake = api((it) => (it.url.endsWith('/config') ? {status: 200, body: answer} : {status: 202, body: {}}));
    const client = new ViaVeritas({key: SERVER_KEY, fetch: fake.impl, flushInterval: 0});
    const local = new LocalExperiments(client, {refreshInterval: 0});
    await local.ready();
    await local.refresh();
    assert.equal(local.current?.version, undefined, 'nothing is held before a ruleset it reads');
    assert.equal(local.getBoolean('new-checkout', false, {device_id: 'd1', app_version: '2.1.0'}), false);

    answer = {version: 'r1', ruleset};
    await local.refresh();
    answer = {version: 'r2', ruleset: {...ruleset, format: 3, features: {}}};
    await local.refresh();
    assert.equal(local.current?.version, 'r1', 'an unknown format keeps the ruleset held');
    assert.equal(local.getBoolean('new-checkout', false, {device_id: 'd1', app_version: '2.1.0'}), true);
    local.close();
    await client.close();
});
