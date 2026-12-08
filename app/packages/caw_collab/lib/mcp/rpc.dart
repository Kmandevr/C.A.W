// JSON-RPC 2.0 as MCP uses it: the error codes, an error to throw from a handler, and the HTTP reply a request gets.

/// The error codes the connector sends: JSON-RPC's own, and the ones MCP 2026-07-28 defines (-32020 to -32022).
abstract final class RpcCodes {
  static const parseError = -32700;
  static const invalidRequest = -32600;
  static const methodNotFound = -32601;
  static const invalidParams = -32602;
  static const internalError = -32603;
  static const headerMismatch = -32020;
  static const missingRequiredClientCapability = -32021;
  static const unsupportedProtocolVersion = -32022;
}

/// A JSON-RPC error a handler throws; the server turns it into the error response, with [httpStatus] on HTTP.
class RpcError implements Exception {
  const RpcError(this.code, this.message, {this.data, this.httpStatus = 400});
  final int code;
  final String message;
  final Object? data;
  final int httpStatus;

  Map<String, Object?> toJson() => {'code': code, 'message': message, if (data != null) 'data': data};

  @override
  String toString() => 'RpcError($code): $message';
}

/// What one HTTP request gets back: a status, a JSON body (null: none) and extra headers.
class McpReply {
  const McpReply(this.status, [this.body, this.headers = const {}]);
  final int status;
  final Map<String, Object?>? body;
  final Map<String, String> headers;

  /// A JSON-RPC error response; [id] is left out when the request's id isn't known.
  factory McpReply.error(int status, Object? id, RpcError e, {Map<String, String> headers = const {}}) =>
      McpReply(status, {'jsonrpc': '2.0', 'id': ?id, 'error': e.toJson()}, headers);

  factory McpReply.result(Object id, Map<String, Object?> result) => McpReply(200, {'jsonrpc': '2.0', 'id': id, 'result': result});
}
