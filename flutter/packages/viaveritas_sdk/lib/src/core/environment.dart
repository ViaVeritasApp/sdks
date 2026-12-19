/// The host each channel's builds talk to unless told otherwise: `development` for `x.y.z-dev.N` builds, `staging` for
/// `x.y.z-rc.N`, `production` for `x.y.z`.
const baseUrls = {
  'development': 'https://edge-dev.viaveritas.app',
  'staging': 'https://edge-staging.viaveritas.app',
  'production': 'https://edge.viaveritas.app',
};

// Stamped by scripts/release.mjs into a release's tag: the branch the build came from, and its version.
/// The channel this build was released on; `production` in the source tree.
const channel = 'development';

/// This SDK's version, sent with every request as `x-viaveritas-sdk: dart/<version>`; `0.0.0-local` in the source tree.
const sdkVersion = '0.2.0-dev.13';

/// The API a client calls unless given its own `baseUrl`: its channel's.
String get defaultBaseUrl => baseUrls[channel]!;
