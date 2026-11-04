/// One app's connection to ViaVeritas, shared by every ViaVeritas package.
library;

export 'src/app_key.dart';
export 'src/client.dart';
export 'src/environment.dart' show baseUrls, channel, defaultBaseUrl, sdkVersion;
export 'src/http.dart' show HttpResult, Transport, TransportRequest, TransportResponse, ViaVeritasException, httpTransport;
export 'src/json.dart';
export 'src/platform.dart';
export 'src/queue.dart' show QueuedEvent;
