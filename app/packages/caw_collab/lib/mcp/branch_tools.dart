// The connector's caw_branch tool (owner, 2026-12-09: "local branches that can be merged back so you can do
// experimentation without accidentally breaking something"): list, create, switch, merge into main, discard and
// status of the open project's local branches. The app keeps them ([AgentBranches]); agent_tools.dart lists the tool
// and sends its calls here, each passing the user's permissions by what it does.
import 'dart:convert';

import 'edits.dart';
import 'permissions.dart';
import 'tools.dart';
import 'workspace.dart';

/// The app's side of caw_branch: each call returns the result as JSON data, or throws [EditRefused] with why not.
abstract interface class AgentBranches {
  /// [action] is list, status, create, switch, merge or discard; [name] the branch (create, switch, merge,
  /// discard); [replace]: a merge takes the branch whole even when main changed too.
  Future<Map<String, Object?>> branch(String action, {String? name, bool replace = false});
}

const _actions = ['list', 'status', 'create', 'switch', 'merge', 'discard'];

/// caw_branch's definition.
const McpTool branchTool = McpTool(name: 'caw_branch', title: 'Project branches', description: 'Local branches of '
    'the open project, full copies kept on this device: list or status, create (a copy of the open state, opened), '
    'switch, merge (a branch into main, main\'s old state kept as a restore point) and discard. Switch and merge '
    'are one undoable step each. While the user hosts the song live, create makes a closed snapshot (switch is '
    'refused) and merge lands in the live song as ordinary edits; members of a session can\'t branch the host\'s song.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'action': {'type': 'string', 'enum': _actions},
        'name': {'type': 'string', 'maxLength': 32, 'description': 'the branch ("main" is the song itself)'},
        'replace': {'type': 'boolean', 'description': 'merge: the branch\'s version whole, even where main changed '
            'since the branch point (default: by track when both changed)'},
      },
      'required': ['action'],
      'additionalProperties': false,
    },
    destructive: true);

/// What [action] is checked as: reads ask nothing, a create or switch is an edit, a merge or discard overwrites.
AgentCategory branchCategory(String action) => switch (action) {
      'list' || 'status' => AgentCategory.read,
      'create' || 'switch' => AgentCategory.edit,
      _ => AgentCategory.destructive,
    };

/// Runs a caw_branch call with arguments [a] on [branches] (null: this host has none), after the user's permission
/// for what it does ([book]'s gate). Throws [ArgumentError] for arguments that don't fit.
Future<ToolResult> branchToolCall(Map<String, Object?> a, {required AgentBranches? branches,
    required AgentWorkspace workspace, required AgentEditBook book, required AgentIdentity agent,
    required String client}) async {
  final action = a['action'], name = a['name'], replace = a['replace'];
  if (action is! String || !_actions.contains(action)) throw ArgumentError('action is one of ${_actions.join(', ')}');
  if (name != null && (name is! String || name.isEmpty || name.length > 32)) {
    throw ArgumentError('name is a branch name of 1-32 characters');
  }
  if (replace != null && replace is! bool) throw ArgumentError('replace is true or false');
  if (name == null && const {'create', 'switch', 'merge', 'discard'}.contains(action)) {
    throw ArgumentError('$action needs a name');
  }
  if (branches == null) return ToolResult.error('C.A.W has no branches here');
  if (action != 'list' && action != 'status') {
    final blocked = workspace.editBlocked;
    if (blocked != null) return ToolResult.error(blocked);
  }
  final label = switch (action) {
    'create' => 'Create branch "${plainAiText(name! as String, 32)}"',
    'switch' => 'Switch to branch "${plainAiText(name! as String, 32)}"',
    'merge' => 'Merge branch "${plainAiText(name! as String, 32)}" into main',
    'discard' => 'Discard branch "${plainAiText(name! as String, 32)}"',
    _ => 'Read the branches',
  };
  final Gate g;
  try {
    g = await book.gate(branchCategory(action), 'caw_branch', agent, client: client, label: label);
  } on EditRefused catch (e) {
    return ToolResult.error(e.message);
  }
  if (!g.allowed) {
    final r = g.request!;
    final data = {...r.toJson(), 'next': 'The user has not allowed it: ask them, or check with caw_edit_status.'};
    return ToolResult(jsonEncode(data), structured: data, isError: true);
  }
  ToolResult out;
  try {
    final data = await branches.branch(action, name: name as String?, replace: replace == true);
    out = ToolResult.data(data, jsonEncode(data));
  } on EditRefused catch (e) {
    out = ToolResult.error(e.message);
  }
  if (g.request case final allowed?) book.finished(allowed, failure: out.isError ? out.text : null);
  return out;
}
