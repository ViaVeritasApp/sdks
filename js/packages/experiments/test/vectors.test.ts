import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {bucket, canonicalJson, compareVersions, evaluateFeature, murmur3, TRuleset} from '../src/index.js';

// The vectors every SDK and the API run (`spec/test-vectors/experiments.json`): any difference fails.
const vectors = JSON.parse(readFileSync(new URL('../../../../../spec/test-vectors/experiments.json', import.meta.url), 'utf8')) as {
    format: number;
    murmur3: {input: string; seed: number; hash: number}[];
    bucket: {salt: string; id: string; bucket: number}[];
    versions: {a: string; b: string; compare: number | null}[];
    evaluate: {ruleset: TRuleset; cases: {name: string; feature: string; context: Record<string, unknown>; value: unknown; reason: string; rule_id?: string}[]};
};

test('the vectors are the format this SDK reads', () => assert.equal(vectors.format, 1));

test('murmur3', () => {
    for (const it of vectors.murmur3) assert.equal(murmur3(it.input, it.seed), it.hash, JSON.stringify(it.input));
});

test('bucket', () => {
    for (const it of vectors.bucket) assert.equal(bucket(it.salt, it.id), it.bucket, `${it.salt}:${it.id}`);
});

test('versions', () => {
    for (const it of vectors.versions) assert.equal(compareVersions(it.a, it.b), it.compare, `${it.a} vs ${it.b}`);
});

test('evaluate', () => {
    for (const it of vectors.evaluate.cases) {
        const result = evaluateFeature(vectors.evaluate.ruleset, it.feature, it.context);
        assert.equal(canonicalJson({value: result.value, reason: result.reason, rule_id: result.rule_id}), canonicalJson({value: it.value, reason: it.reason, rule_id: it.rule_id}), it.name);
    }
});
