# ViaVeritas for Go

`github.com/ViaVeritasApp/sdks/go`, one package, `viaveritas`: the core and every feature, pure Go with no dependencies
beyond the standard library (Go 1.22 or later). Most at home on a server, with a server key; a command-line tool or a
desktop app takes a client key.

```sh
go get github.com/ViaVeritasApp/sdks/go@latest
```

```go
import "github.com/ViaVeritasApp/sdks/go/viaveritas"
```

Releases are the repository's tags `go/vX.Y.Z`, beside the `vX.Y.Z` of every other language: there is no registry and
nothing to sign in to. Pre-releases are tags too: `@v0.2.0-rc.7` (talking to `edge-staging.`), `@v0.2.0-dev.42`
(`edge-dev.`); `@latest` never picks one.

## On a server (server key)

The rules are downloaded (on start, then every 30 s, a `304` while they are unchanged) and every device's values decided
here, with no request per read. Each read names the device it is for.

```go
client, err := viaveritas.New(os.Getenv("VIAVERITAS_SERVER_KEY"), viaveritas.Options{})
if err != nil {
	log.Fatal(err) // only for a key that isn't an app key
}
defer client.Close(context.Background()) // sends what waits

flags, err := viaveritas.NewLocalExperiments(client, viaveritas.LocalExperimentsOptions{})
if err != nil {
	log.Fatal(err) // only for a client key
}
defer flags.Close()
flags.Ready(ctx) // the first download, or 5 s

device := viaveritas.Attributes{"device_id": "3f0c…", "user_id": "u-42", "app_version": "2.3.0", "plan": "pro"}
flags.GetBool(device, "new-checkout", false)      // the fallback when missing or of another type
flags.GetString(device, "button-label", "Buy")
flags.GetFloat(device, "free-shipping-from", 50)
flags.GetInt(device, "page-size", 20)
flags.GetJSON(device, "onboarding", map[string]any{"steps": 3.0})

flags.Track(device, "purchase", viaveritas.WithAmount(24.9), viaveritas.WithProperties(map[string]any{"sku": "A-1"}))
flags.OnChange(func(keys []string) { /* the rules were downloaded anew */ })
```

`device_id` is required: it is what rollouts and experiments count, and what the month's devices are. It must be an id
your server issued or authenticated (a signed-in account's device, a session you made), never one a request makes up:
every new id counts toward the organization's monthly devices. A device whose `device_id` isn't text of 1 to 255
characters is still evaluated, but nothing is counted or sent for it, and `Track` refuses it. Reading a value tells the
API of the device once a UTC day, and an experiment's value reports the device's exposure once per variant, which is
what the experiment's results count. `flags.Evaluate(device, key)` gives the value with its reason and rule, and counts
nothing.

## In a tool or an app (client key)

The API evaluates the rules and answers only this device's values. `FileStorage` keeps the device id, the values and
the events not sent yet between runs.

```go
client, err := viaveritas.New("vvpk_live_…", viaveritas.Options{
	Storage:    viaveritas.FileStorage(filepath.Join(configDir, "viaveritas.json")),
	Attributes: viaveritas.Attributes{"platform": runtime.GOOS, "app_version": version},
})
flags, err := viaveritas.NewExperiments(client, viaveritas.ExperimentsOptions{})
flags.Ready(ctx) // the first read, or 3 s with the values kept

flags.GetBool("new-checkout", false)
flags.Track("purchase", viaveritas.WithAmount(24.9))
flags.Identify("u-42") // a signed-in user; "" on sign-out
```

Values are read again every 5 minutes, when the user or the attributes change (`client.SetAttributes`,
`client.SetUserID`), and on `flags.Refresh(ctx)`.

## The client

| Option | |
|---|---|
| `BaseURL` | The host to call; a release's default is `https://edge.viaveritas.app` |
| `DeviceID` | The app's own device id; else a random one, kept in `Storage` |
| `UserID`, `Attributes` | Who uses the device, and what describes it |
| `Storage` | `MemoryStorage()` unless given; `FileStorage(path)` for a tool or an app |
| `Lifecycle` | When the app comes and goes; none on a server |
| `Headers` | A native app's `x-app-package` or `x-ios-bundle-id`, which its key may be restricted to |
| `FlushInterval`, `FlushAt` | Events go every 10 s (negative: never by time), or at once when 50 wait |
| `HTTPClient`, `Timeout`, `Logger` | A `*slog.Logger`; errors only to standard error unless given |

Events are checked against what the API takes before they are queued: one without a `device_id` of 1 to 255
characters, that can't be written as JSON, or over 32 KB is dropped and logged; a `user_id` over 255 characters is left
out, and so is a property the API wouldn't take (`WithProperties` keeps the first 50 by name, each name 1 to 64
characters and each value text up to 1024 characters, a finite number, yes or no, or nil). Each route holds at most 1000
events and 1 MB; when it is full a new event is dropped, never one already waiting. Batches carry at most 500 events and
1 MB. A batch the API refuses as malformed is split until the one event at fault is dropped alone, so it never costs the
others.

Everything is safe for use by many goroutines. Only the constructors return errors (and `Track`, for an event name
that isn't 1 to 128 characters or, with a server key, a device without a `device_id` of 1 to 255); after them nothing
fails into the app: what goes wrong is logged, and the SDK goes on with what it holds.

## Developing

```sh
cd go
go vet ./...
go test -race ./...   # the shared test vectors (../spec/test-vectors) included
```
