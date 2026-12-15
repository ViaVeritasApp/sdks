import assert from 'node:assert/strict';
import {test} from 'node:test';
import {evaluateAll, evaluateFeature, Experiments, LocalExperiments, Logger, memoryStorage, TRuleset, ViaVeritas} from '../src/index.js';
import {eventDevice, trackEvent} from '../src/experiments/events.js';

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

function recorder() {
    const said: {level: string; message: string}[] = [];
    const logger: Logger = {
        debug: () => {},
        warn: (message) => void said.push({level: 'warn', message}),
        error: (message) => void said.push({level: 'error', message}),
    };
    return {logger, said};
}

test('an event carries the device fields only within what the API takes', () => {
    assert.deepEqual(eventDevice({platform: 'p'.repeat(33), app_version: '2.0', os_version: '', language: 'el-GR', country: 'gr'}), {app_version: '2.0', language: 'el-GR', country: 'GR'});
    assert.deepEqual(eventDevice({country: '12'}), {});
    assert.deepEqual(eventDevice({country: 'GRC'}), {});
    assert.deepEqual(eventDevice({country: 'é1'}), {});
    assert.deepEqual(eventDevice({language: 'l'.repeat(17), os_version: 'o'.repeat(64), platform: 5}), {os_version: 'o'.repeat(64)});
});

test('a tracked event keeps the first 50 properties the API takes', () => {
    const properties: Record<string, unknown> = {
        nan: NaN,
        inf: -Infinity,
        list: ['a'],
        map: {a: 1},
        '': 'empty name',
        ['n'.repeat(65)]: 'long name',
        long: 'v'.repeat(1025),
        text: 'v'.repeat(1024),
        none: null,
        yes: true,
    };
    for (let i = 0; i < 60; i++) properties[`p${i}`] = i;
    const event = trackEvent('purchase', {amount: NaN, properties: properties as Record<string, string>});
    const kept = Object.keys(event.properties!);
    assert.equal(kept.length, 50);
    assert.deepEqual(kept.slice(0, 4), ['text', 'none', 'yes', 'p0']);
    assert.equal('amount' in event, false);
    assert.throws(() => trackEvent('n'.repeat(129)));
    assert.throws(() => trackEvent(42 as unknown as string));
});

test('a device_id that is not text of 1 to 255 characters is evaluated, but never counted or sent', async () => {
    const fake = api((it) => (it.url.endsWith('/config') ? {status: 200, body: {version: 'r1', ruleset}} : {status: 202, body: {}}));
    const {logger, said} = recorder();
    const client = new ViaVeritas({key: SERVER_KEY, fetch: fake.impl, flushInterval: 0, logger});
    const local = new LocalExperiments(client, {refreshInterval: 0});
    await local.ready();
    for (const device_id of ['', '   ', 'd'.repeat(256), {toString: null, valueOf: null}, ['d1'], 7]) {
        const context = {device_id, app_version: '2.1.0'} as unknown as {device_id: string};
        assert.equal(local.getBoolean('new-checkout', false, context), true);
        local.track(context, 'purchase');
    }
    local.getBoolean('new-checkout', false, {device_id: 'd1', user_id: 'u'.repeat(256), app_version: '2.1.0'});
    local.track({device_id: 'd1', user_id: 'u1'}, 'purchase');
    await tick();
    await client.flush();
    const events = fake.events();
    assert.deepEqual(events.map((it) => `${it.type}:${it.device_id}:${it.user_id ?? '-'}`), ['identify:d1:-', 'track:d1:u1']);
    assert.equal(said.filter((it) => it.message.includes('was dropped')).length, 6);
    local.close();
    await client.close();
});

test('prerequisites are worked out once per evaluation, however they are layered', () => {
    const features: TRuleset['features'] = {};
    const layers = 40;
    for (let i = 0; i < layers; i++) {
        for (const side of ['a', 'b']) {
            features[`${side}${i}`] = {
                type: 'boolean',
                default: false,
                enabled: true,
                prerequisites: i + 1 < layers ? [{key: `a${i + 1}`, value: true}, {key: `b${i + 1}`, value: true}] : [],
                rules: [{id: RULE, type: 'force', conditions: null, value: true}],
            };
        }
    }
    const layered: TRuleset = {...ruleset, features};
    const started = Date.now();
    assert.equal(evaluateFeature(layered, 'a0', {device_id: 'd1'}).value, true);
    assert.equal(Object.keys(evaluateAll(layered, {device_id: 'd1'})).length, layers * 2);
    assert.ok(Date.now() - started < 1_000);

    const cycle: TRuleset = {...ruleset, features: {
        x: {type: 'boolean', default: false, enabled: true, prerequisites: [{key: 'y', value: true}], rules: [{id: RULE, type: 'force', conditions: null, value: true}]},
        y: {type: 'boolean', default: false, enabled: true, prerequisites: [{key: 'x', value: true}], rules: [{id: RULE, type: 'force', conditions: null, value: true}]},
    }};
    assert.equal(evaluateFeature(cycle, 'x', {device_id: 'd1'}).reason, 'prerequisite');
});

test('a test device is forced only by its own entries', () => {
    const forced: TRuleset = {...ruleset, overrides: {d1: {'new-checkout': true}}};
    assert.equal(evaluateFeature(forced, 'new-checkout', {device_id: 'd1'}).reason, 'override');
    assert.equal(evaluateFeature(forced, 'new-checkout', {device_id: '__proto__'}).reason, 'default');
    assert.equal(evaluateFeature(forced, 'new-checkout', {device_id: 'constructor'}).reason, 'default');
    const inherited: TRuleset = {...ruleset, features: {...ruleset.features, toString: ruleset.features['new-checkout']}, overrides: {d1: {'new-checkout': true}}};
    assert.equal(evaluateFeature(inherited, 'toString', {device_id: 'd1'}).reason, 'default');
    assert.equal(evaluateFeature(ruleset, 'hasOwnProperty', {device_id: 'd1'}).reason, 'unknown');
});

const valuesFor = (user: unknown) => ({version: `v-${user}`, features: {label: {value: `for ${user}`, reason: 'force', rule_id: RULE}}});

test('a user change during a read reads again, so the new user never gets the previous one\'s values', async () => {
    const answers: {user: unknown; resolve: () => void}[] = [];
    const seen: unknown[] = [];
    const impl = (async (url: string, init: RequestInit = {}) => {
        if (!url.endsWith('/evaluate')) return new Response('{}', {status: 202});
        const user = JSON.parse(String(init.body)).context.user_id ?? null;
        seen.push(user);
        await new Promise<void>((resolve) => answers.push({user, resolve}));
        return new Response(JSON.stringify(valuesFor(user)), {status: 200});
    }) as typeof fetch;
    const client = new ViaVeritas({key: CLIENT_KEY, fetch: impl, flushInterval: 0, userId: 'A'});
    const flags = new Experiments(client, {refreshInterval: 0, readyTimeout: 10_000});
    while (!answers.length) await tick();

    flags.identify('B');
    const refreshed = flags.refresh();
    answers[0].resolve();
    while (answers.length < 2) await tick();
    assert.equal(flags.getString('label', 'fallback'), 'fallback', "A's answer is thrown away");
    answers[1].resolve();
    await refreshed;
    assert.deepEqual(seen, ['A', 'B']);
    assert.equal(flags.getString('label', 'fallback'), 'for B');
    flags.close();
    await client.close();
});

test('a read whose context keeps changing gives up after five tries and keeps the values held', async () => {
    let flags!: Experiments;
    let reads = 0;
    const {logger, said} = recorder();
    const impl = (async () => {
        const read = ++reads;
        await tick();
        if (read > 1) flags.client.setAttributes({n: read});
        return new Response(JSON.stringify(valuesFor(read)), {status: 200});
    }) as typeof fetch;
    const client = new ViaVeritas({key: CLIENT_KEY, fetch: impl, flushInterval: 0, logger});
    flags = new Experiments(client, {refreshInterval: 0});
    await flags.ready();
    assert.equal(flags.getString('label', 'x'), 'for 1');
    await flags.refresh();
    assert.equal(reads, 6, 'the first read and five tries');
    assert.equal(flags.getString('label', 'x'), 'for 1');
    assert.ok(said.some((it) => it.message.includes('kept changing')));
    flags.close();
    await client.close();
});

test('values kept from last time are served only to the same device and user', async () => {
    const storage = memoryStorage();
    const online = api((it) => ({status: 200, body: valuesFor(it.body?.context?.user_id ?? null)}));
    const first = new ViaVeritas({key: CLIENT_KEY, storage, fetch: online.impl, flushInterval: 0, userId: 'u1'});
    const flags = new Experiments(first, {refreshInterval: 0});
    await flags.ready();
    flags.close();
    await first.close();

    const offline = (async () => { throw new TypeError('offline'); }) as typeof fetch;
    const quiet = {debug() {}, warn() {}, error() {}};
    for (const [userId, expected] of [['u1', 'for u1'], ['u2', 'fallback'], [undefined, 'fallback']] as const) {
        const client = new ViaVeritas({key: CLIENT_KEY, storage, fetch: offline, flushInterval: 0, userId, logger: quiet});
        const again = new Experiments(client, {refreshInterval: 0});
        await again.ready();
        assert.equal(again.getString('label', 'fallback'), expected, `user ${userId}`);
        again.close();
        await client.close();
    }
});

test('a change of user drops the values held at once; an attribute change keeps them', async () => {
    let up = true;
    const fake = api((it) => (up ? {status: 200, body: valuesFor(it.body?.context?.user_id ?? null)} : {status: 503, body: {}}));
    const client = new ViaVeritas({key: CLIENT_KEY, fetch: fake.impl, flushInterval: 0, userId: 'u1', logger: {debug() {}, warn() {}, error() {}}});
    const flags = new Experiments(client, {refreshInterval: 0});
    await flags.ready();
    const told: string[][] = [];
    flags.onChange((changed) => told.push(changed));
    up = false;

    client.setAttributes({plan: 'pro'});
    await flags.refresh();
    assert.equal(flags.getString('label', 'fallback'), 'for u1', 'a failed read after an attribute change keeps the values');

    flags.identify(null);
    assert.equal(flags.getString('label', 'fallback'), 'fallback', 'signing out drops them at once');
    assert.deepEqual(told, [['label']]);
    await flags.refresh();
    up = true;
    flags.identify('u2');
    await flags.refresh();
    assert.equal(flags.getString('label', 'fallback'), 'for u2');
    flags.close();
    await client.close();
});
