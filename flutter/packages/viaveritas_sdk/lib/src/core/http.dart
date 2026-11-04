import 'dart:convert';

import 'package:http/http.dart' as http;

/// A refusal from the API: its status (0 for the network), its `message_code`, and the wait it asked for when throttled.
class ViaVeritasException implements Exception {
  ViaVeritasException(this.message, this.status, this.code, this.retryAfter);

  final String message;
  final int status;
  final String? code;
  final Duration? retryAfter;

  /// Worth sending again later: the network, a throttle, a timeout or the server's own failure.
  bool get retryable => status == 0 || status == 408 || status == 429 || status >= 500;

  @override
  String toString() => 'ViaVeritasException($status, ${code ?? '-'}): $message';
}

class TransportRequest {
  TransportRequest(this.method, this.url, this.headers, this.body, this.timeout);

  final String method;
  final Uri url;
  final Map<String, String> headers;
  final String? body;
  final Duration timeout;
}

class TransportResponse {
  TransportResponse(this.status, this.body, this.headers);

  final int status;
  final String body;

  /// Lowercase names.
  final Map<String, String> headers;
}

class HttpResult {
  HttpResult(this.status, this.body, this.etag);

  final int status;
  final Object? body;
  final String? etag;
}

/// Sends one request: what the client calls with, and what tests replace.
typedef Transport = Future<TransportResponse> Function(TransportRequest request);

/// `package:http`, on every platform Flutter runs on.
Future<TransportResponse> httpTransport(TransportRequest request) async {
  final message = http.Request(request.method, request.url)..headers.addAll(request.headers);
  if (request.body != null) message.body = request.body!;
  final response = await http.Response.fromStream(await message.send().timeout(request.timeout));
  return TransportResponse(
      response.statusCode, utf8.decode(response.bodyBytes), response.headers.map((key, value) => MapEntry(key.toLowerCase(), value)));
}

Future<HttpResult> send(Transport transport, TransportRequest request) async {
  final TransportResponse response;
  try {
    response = await transport(request);
  } catch (error) {
    throw ViaVeritasException('network: $error', 0, null, null);
  }
  final etag = response.headers['etag'];
  if (response.status == 304) return HttpResult(304, null, etag);
  Object? body;
  if (response.body.isNotEmpty) {
    try {
      body = jsonDecode(response.body);
    } catch (_) {
      body = null;
    }
  }
  if (response.status >= 200 && response.status < 300) return HttpResult(response.status, body, etag);
  final error = body is Map ? body : const {};
  final retry = double.tryParse(response.headers['retry-after'] ?? '');
  throw ViaVeritasException(
    error['message'] is String ? error['message'] as String : 'HTTP ${response.status}',
    response.status,
    error['message_code'] is String ? error['message_code'] as String : null,
    retry != null && retry > 0 ? Duration(milliseconds: (retry * 1000).round()) : null,
  );
}
