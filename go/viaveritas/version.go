package viaveritas

// Stamped by scripts/release.mjs at release: Go builds a module from its tag as it is, so the source holds them.

// SDKVersion is this SDK's version, sent with every request as `x-viaveritas-sdk: go/<version>`; 0.0.0-local in the
// source tree.
const SDKVersion = "0.2.0-dev.16"

// Channel is the channel this build was released on: "development" (x.y.z-dev.N), "staging" (x.y.z-rc.N) or
// "production" (x.y.z, and the source tree).
const Channel = "development"

// BaseURLs is the host each channel's builds talk to unless told otherwise.
var BaseURLs = map[string]string{
	"development": "https://edge-dev.viaveritas.app",
	"staging":     "https://edge-staging.viaveritas.app",
	"production":  "https://edge.viaveritas.app",
}

// DefaultBaseURL is the API a client calls unless given [Options.BaseURL]: its channel's.
var DefaultBaseURL = BaseURLs[Channel]
