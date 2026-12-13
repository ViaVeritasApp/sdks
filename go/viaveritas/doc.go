// Package viaveritas is ViaVeritas for Go, in one package: one app's connection to ViaVeritas (the app's key, the
// device's id, what describes the device, and one queue of events sent in batches), and on it feature flags, remote
// config and A/B tests. Features, their rules per environment, experiments and their metrics are made in the
// ViaVeritas portal; this package reads their values.
//
// A server holds a server key (vvsk_…) and evaluates locally with [LocalExperiments]: it downloads the app's rules and
// decides each device's values itself, with no request per read. A command-line tool or a desktop app holds a client
// key (vvpk_…) and reads its own device's values from the API with [Experiments].
//
//	client, err := viaveritas.New(os.Getenv("VIAVERITAS_SERVER_KEY"), viaveritas.Options{})
//	if err != nil {
//		log.Fatal(err)
//	}
//	defer client.Close(context.Background())
//
//	flags, err := viaveritas.NewLocalExperiments(client, viaveritas.LocalExperimentsOptions{})
//	if err != nil {
//		log.Fatal(err)
//	}
//	defer flags.Close()
//	flags.Ready(ctx)
//
//	device := viaveritas.Attributes{"device_id": "3f0c…", "user_id": "u-42", "plan": "pro"}
//	if flags.GetBool(device, "new-checkout", false) {
//		// …
//	}
//	flags.Track(device, "purchase", viaveritas.WithAmount(24.9))
//
// The device_id a server names must be an id the app's server issued or authenticated, never one a request makes up:
// each new one counts toward the organization's monthly devices. A device whose device_id isn't text of 1 to 255
// characters is evaluated, but nothing is counted or sent for it.
//
// Events wait in the client's queue, per route, and are checked against what the API takes before they join it: one
// without a device_id of 1 to 255 characters, that can't be written as JSON, or over 32 KB is dropped (logged), and a
// user_id over 255 characters is left out. A route holds at most 1000 events and 1 MB; when it is full a new event is
// dropped, never one already waiting. They go in batches of at most 500 events and 1 MB.
//
// Only the constructors return errors. After them nothing fails into the app: what goes wrong is logged, and the SDK
// goes on with the values it holds.
package viaveritas
