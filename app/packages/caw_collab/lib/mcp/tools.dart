// What an MCP server's tools are: a tool's definition, a call's result, who is calling, and the host that lists and
// runs them.

/// One tool as `tools/list` shows it.
class McpTool {
  const McpTool({
    required this.name,
    required this.title,
    required this.description,
    required this.inputSchema,
    this.readOnly = false,
    this.destructive = false,
    this.idempotent = false,
  });

  final String name, title, description;
  final Map<String, Object?> inputSchema;

  /// The tool annotations' hints (MCP's ToolAnnotations, in every revision served; untrusted for a client, for the
  /// AI's own planning). ChatGPT asks the user to confirm every call of a tool without `readOnlyHint: true` ([Fact]
  /// OpenAI's docs, checked 2026-12-08). [destructive]: the tool can delete or overwrite what was there.
  final bool readOnly, destructive, idempotent;

  Map<String, Object?> toJson() => {
        'name': name,
        'title': title,
        'description': description,
        'inputSchema': inputSchema,
        'annotations': {
          'title': title,
          'readOnlyHint': readOnly,
          'destructiveHint': destructive,
          'idempotentHint': idempotent,
          'openWorldHint': false,
        },
      };
}

/// A tool call's result: text for the model, the same data as structured content, and whether it failed.
class ToolResult {
  const ToolResult(this.text, {this.structured, this.isError = false});

  /// A result whose text is [data] as JSON and whose structured content is [data].
  factory ToolResult.data(Map<String, Object?> data, String text) => ToolResult(text, structured: data);

  /// A failure the AI can act on (a refused edit, a bad argument), reported as a result with `isError`.
  factory ToolResult.error(String message, {Map<String, Object?>? data}) =>
      ToolResult(message, structured: {'error': message, ...?data}, isError: true);

  final String text;
  final Map<String, Object?>? structured;
  final bool isError;

  Map<String, Object?> toJson() => {
        'content': [
          {'type': 'text', 'text': text}
        ],
        if (structured != null) 'structuredContent': structured,
        'isError': isError,
      };
}

/// Who made a call: what the client says it is (self-reported, for display only) and the protocol era it spoke.
class McpCaller {
  const McpCaller({this.clientName, this.clientVersion, required this.protocolVersion});
  final String? clientName, clientVersion;
  final String protocolVersion;

  /// A short label for logs and approval prompts.
  String get label => clientName == null ? 'AI client' : clientVersion == null ? clientName! : '$clientName $clientVersion';
}

/// What lists and runs the server's tools.
abstract interface class McpToolHost {
  List<McpTool> get tools;

  /// Runs [name] with [arguments]. Throws [ArgumentError] for arguments that don't fit the tool's schema (sent back
  /// as invalid params); any other failure comes back as a [ToolResult.error].
  Future<ToolResult> call(String name, Map<String, Object?> arguments, McpCaller caller);
}
