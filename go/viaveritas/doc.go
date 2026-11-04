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
// Only the constructors return errors. After them nothing fails into the app: what goes wrong is logged, and the SDK
// goes on with the values it holds.
package viaveritas
