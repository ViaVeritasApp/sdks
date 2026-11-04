package viaveritas

import "strings"

// KeyKind is what a key is: a client key (vvpk_…) is public and ships in apps, where the API answers only that
// device's values; a server key (vvsk_…) is secret, stays on servers, and downloads the rules to evaluate locally.
type KeyKind string

const (
	// KeyClient is a client key, vvpk_…: read with [Experiments].
	KeyClient KeyKind = "client"
	// KeyServer is a server key, vvsk_…: read with [LocalExperiments].
	KeyServer KeyKind = "server"
)

// KeyEnvironment is the kind of the app's environment a key serves: a live key a production one, a test key a
// development one. The key itself names the exact environment to the API.
type KeyEnvironment string

const (
	// EnvironmentDevelopment is what a test key (vvpk_test_…, vvsk_test_…) serves.
	EnvironmentDevelopment KeyEnvironment = "development"
	// EnvironmentProduction is what a live key (vvpk_live_…, vvsk_live_…) serves.
	EnvironmentProduction KeyEnvironment = "production"
)

var (
	keyKinds        = map[string]KeyKind{"vvpk": KeyClient, "vvsk": KeyServer}
	keyEnvironments = map[string]KeyEnvironment{"test": EnvironmentDevelopment, "live": EnvironmentProduction}
)

// ParseKey says what an app key is: its kind and the kind of environment it serves. Spaces around it are ignored; ok
// is false when it isn't an app key (vvpk_ or vvsk_, then live or test, then the secret).
//
//	ParseKey("vvpk_live_abc") // KeyClient, EnvironmentProduction, true
//	ParseKey("nope")          // "", "", false
func ParseKey(key string) (kind KeyKind, environment KeyEnvironment, ok bool) {
	parts := strings.Split(strings.TrimSpace(key), "_")
	if len(parts) < 3 || parts[2] == "" {
		return "", "", false
	}
	kind, okKind := keyKinds[parts[0]]
	environment, okEnvironment := keyEnvironments[parts[1]]
	if !okKind || !okEnvironment {
		return "", "", false
	}
	return kind, environment, true
}
