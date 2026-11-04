# The SDK spec

What every ViaVeritas SDK does, whatever its language. The API is the authority: when this spec and the API disagree,
the API wins, and this spec is fixed.

| File | What it settles |
|---|---|
| [`http.md`](http.md) | The routes an SDK calls, how it authenticates, what it sends and gets back, errors and limits |
| [`engine.md`](engine.md) | Hashing, bucketing, versions, conditions and evaluation: how a feature's value is decided |
| [`sdk.md`](sdk.md) | How an SDK behaves: the device id, storage, refreshing, exposures, events, the public API's shape |
| [`test-vectors/`](test-vectors/) | Cases every SDK's tests and the API's `npm run cmd experiments verify` run; any difference is a bug |

## The vectors are shared with the API

`test-vectors/experiments.json` is the same file as the API's `resources/experiments/test-vectors.json`. When the API's
engine changes, its vectors change in the same change, and this copy follows (`scripts/sync-vectors.sh`, run with the API
checked out beside this repository, copies it and says whether anything moved). An SDK that fails a vector is wrong, never
the vector.
