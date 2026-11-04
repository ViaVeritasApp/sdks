/// The API each channel's builds talk to unless told otherwise.
const baseUrls = {
  'development': 'https://api-dev.viaveritas.app',
  'staging': 'https://api-staging.viaveritas.app',
  'production': 'https://api.viaveritas.app',
};

// Stamped by scripts/release.mjs into a release's tag: the branch the build came from, and its version.
const channel = 'production';
const sdkVersion = '0.0.0-local';

String get defaultBaseUrl => baseUrls[channel]!;
