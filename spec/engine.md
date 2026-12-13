# The engine

How a feature's value is decided. The reference implementation is the API's (`src/endpoints/experiments/engine/`); the
JS SDK's `@viaveritasapp/sdk` (`src/experiments/engine/`) is a line-for-line port. Every SDK that evaluates locally (a server
key) reproduces it exactly, and the vectors prove it.

## Hashing and buckets

- `murmur3(text)`: MurmurHash3 x86 32-bit, seed 0, over the text's **UTF-8 bytes**, as an unsigned 32-bit integer.
- `bucket(salt, id) = murmur3(salt + ":" + id) % 10000`: where an id falls, 0–9999.
- Shares (a rollout's coverage, an experiment's traffic, a variant's weight, a holdout) are hundredths of a percent,
  0–10000: an id is inside a share `c` when its bucket is below `c`. Raising a share only adds ids.

## Versions

`compareVersions(a, b)` is semver's order with any number of numeric parts (`2.1` equals `2.1.0`), a leading `v` allowed,
build metadata (`+…`) ignored, and pre-release identifiers compared semver's way (numbers numerically and before text, a
release after its pre-releases). A numeric identifier is compared exactly however many digits it has (leading zeros
stripped, then the longer is greater, then as text), never through a number type. Text longer than 256 characters, or
anything else, isn't a version: the comparison is null and the condition fails.

## Attributes

The ruleset's `attributes` maps each attribute name to its type: `string`, `number`, `boolean` or `version`. Built in:
`device_id`, `user_id`, `platform`, `country`, `language` (`string`), `app_version`, `os_version` (`version`). A context
value is read as its attribute's type (a number from text, `"true"`/`"false"` as yes or no, anything to text for `string`
and `version`); missing, null, empty, text longer than 1024 characters, or unreadable is absent.

## Conditions

A node is a condition, a segment test, or a group: `{"all": […]}`, `{"any": […]}`, `{"not": node}`. No node matches
everyone. A node deeper than 8 levels fails the whole condition: `not` and `nin_segment` don't turn it around. A group
reads its children in order and stops at the first that decides it (`all` at the first that doesn't hold, `any` at the
first that does), so a node too deep after that is never reached.

- `{"attribute", "operator", "value"}`: `eq`, `neq`, `in`, `nin` (a list), `contains`, `starts_with`, `ends_with` (text
  only), `gt`, `gte`, `lt`, `lte` (numbers and versions only), `exists`. **A comparison with an absent attribute never
  holds, `neq` and `nin` included**; `exists` asks for one, `not` + `exists` for its absence. An unknown attribute or
  operator never holds.
- `{"operator": "in_segment" | "nin_segment", "segment_id"}`: whether the context matches the segment's own node in
  `segments`; an unknown segment never matches (so `nin_segment` of one holds).

## Evaluating a feature

`evaluateFeature(ruleset, key, context)` gives `{value, reason, rule_id?, experiment_id?, variant?}`:

1. Not in `features`: `null`, `unknown` (the app keeps its own fallback).
2. `overrides[context.device_id][key]` exists (a test device): that value, `override`.
3. `enabled` is false (the kill switch): `default`, `disabled`.
4. Each prerequisite is evaluated the same way, once per evaluation however many features ask for it (a cycle fails
   it); its value must equal the one required, compared as canonical JSON (keys sorted). One that doesn't: `default`,
   `prerequisite`.
5. The rules in order; the first that takes the device decides. A rule whose conditions don't match is passed over.
   - `force`: its `value`, `force`.
   - Otherwise the id is `context[bucket_by]` (`device_id` unless said), as text; absent, or not text, a number or yes
     or no, the rule is passed over.
   - `rollout`: `bucket(salt, id) < coverage` gives its `value`, `rollout`; else passed over.
   - `experiment`: the variant below, `experiment` with its `experiment_id` and `variant`; none, passed over.
6. No rule took it: `default`, `default`.

### Assigning a variant

For a rule's `experiment` and the id:

1. A `holdout` and `bucket(holdout.salt, id) < holdout.coverage`: none (held out of every experiment).
2. In a `layer`: `slot = bucket(layer.salt, id)`; outside `[from, to)`, none. Else `bucket(experiment.salt, id) >= traffic`:
   none.
3. `point = bucket(experiment.salt + ":variant", id)`; walk the variants adding their weights; the first whose running
   total exceeds `point` is the variant (the last when weights fall short). A second hash, so changing the traffic never
   moves a device to another variant.

## The ruleset (`format` 2)

```ts
type TRuleset = {
    format: 2;
    app_id: string;
    environment: {id: string; name: string; kind: 'development' | 'production'};  // the app's environment the key serves
    attributes: Record<string, 'string' | 'number' | 'boolean' | 'version'>;
    features: Record<string, {
        type: 'boolean' | 'string' | 'number' | 'json';
        default: Value;
        enabled: boolean;
        prerequisites: {key: string; value: Value}[];
        rules: {
            id: string;
            type: 'force' | 'rollout' | 'experiment';
            conditions: Node | null;
            value?: Value; coverage?: number; salt?: string; bucket_by?: string;
            experiment?: {id: string; salt: string; traffic: number; variants: {key: string; value: Value; weight: number}[]; layer?: {salt: string; from: number; to: number}};
        }[];
    }>;
    segments: Record<string, Node>;
    overrides: Record<string, Record<string, Value>>;
    holdout: {salt: string; coverage: number} | null;
};
```

An SDK refuses a `format` it doesn't know and keeps the ruleset it holds.
