/// The core every feature shares: the app's key, the device's id, storage and one queue of events.
library;

export 'core/app_key.dart';
export 'core/client.dart';
export 'core/environment.dart' show baseUrls, channel, defaultBaseUrl, sdkVersion;
export 'core/http.dart' show HttpResult, Transport, TransportRequest, TransportResponse, ViaVeritasException, httpTransport;
export 'core/json.dart';
export 'core/platform.dart';
export 'core/queue.dart' show QueuedEvent;
