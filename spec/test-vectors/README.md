# Test vectors

`experiments.json` (`format` 1): the cases every SDK runs in its tests, and the API runs with
`npm run cmd experiments verify`. It is the API's `resources/experiments/test-vectors.json`, copied here.

| Part | Each case | Check |
|---|---|---|
| `murmur3` | `input`, `seed`, `hash` | `murmur3(input, seed) == hash` |
| `bucket` | `salt`, `id`, `bucket` | `bucket(salt, id) == bucket` |
| `versions` | `a`, `b`, `compare` | `compareVersions(a, b) == compare` (null when either isn't a version) |
| `evaluate` | one `ruleset`; `cases` of `name`, `feature`, `context`, `value`, `reason`, `rule_id` | `evaluateFeature(ruleset, feature, context)`'s value, reason and rule id, compared as canonical JSON |

Never edit it here: change the API's, then run `scripts/sync-vectors.sh`.
