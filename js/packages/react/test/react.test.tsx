import assert from 'node:assert/strict';
import {test} from 'node:test';
import {renderToString} from 'react-dom/server';
import {ViaVeritas} from '@viaveritas/core';
import {Experiments} from '@viaveritas/experiments';
import {useFeature, ViaVeritasProvider} from '../src/index.js';

const KEY = 'vvpk_live_abcdefghijklmnopqrstuvwxyz012345';

function Checkout() {
    const label = useFeature('button-label', 'Buy');
    const limit = useFeature('limit', 1);
    return <button data-limit={limit}>{label}</button>;
}

test('useFeature reads a value by its fallback\'s type', async () => {
    const fetch = (async () => new Response(JSON.stringify({version: 'v1', features: {'button-label': {value: 'Buy now', reason: 'force'}, limit: {value: 'five', reason: 'force'}}}), {status: 200})) as typeof globalThis.fetch;
    const client = new ViaVeritas({key: KEY, fetch, flushInterval: 0});
    const experiments = new Experiments(client, {refreshInterval: 0});
    await experiments.ready();
    const html = renderToString(
        <ViaVeritasProvider experiments={experiments}>
            <Checkout />
        </ViaVeritasProvider>
    );
    assert.equal(html, '<button data-limit="1">Buy now</button>');
    experiments.close();
    await client.close();
});

test('a hook outside the provider says so', () => {
    assert.throws(() => renderToString(<Checkout />), /ViaVeritasProvider/);
});
