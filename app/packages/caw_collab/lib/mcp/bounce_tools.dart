// The connector's caw_bounce tool (owner, 2026-12-09: "Bounce to audio should also include rendering tracks and so
// on"): a track, a folder's bus or the master, over its clips or a bar range, before or after its fader, rendered
// into an audio clip on a new track or in place of the source (muted, its notes and devices kept). The app renders
// ([AgentBouncer]); the result goes in as one undoable edit ([BounceAction]); agent_tools.dart runs the call.
import 'more_tools.dart' show positionSchema;
import 'tools.dart';
import 'workspace.dart';

/// The app's side of caw_bounce: renders off the UI isolate and answers with [RenderOutcome.action] a
/// [BounceAction] to apply, or why not.
abstract interface class AgentBouncer {
  Future<RenderOutcome> bounce(Map<String, Object?> args);
}

/// caw_bounce's definition.
const McpTool bounceTool = McpTool(name: 'caw_bounce', title: 'Bounce to audio', description: 'Renders a track, a '
    'folder (its bus) or the master, over its clips or a span, before or after its fader, into an audio clip on a '
    'new track or in place of the source (muted, its notes and devices kept). Asks like a render; one undoable edit. '
    'The clip then takes caw_set_clip\'s audio edits.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'source': {'type': 'string', 'description': 'a track or folder track node id, or "master"'},
        'start': positionSchema,
        'end': {'description': 'not included; or length_beats. Default: the source\'s clips (the loop range, else the '
            'song, for the master or a track without clips)'},
        'length_beats': {'type': 'number'},
        'tap': {'type': 'string', 'enum': ['pre', 'post'], 'description': 'pre (default): its instrument and effects '
            'before its fader; the new track takes its fader, pan and sends. post: after its fader and pan'},
        'result': {'type': 'string', 'enum': ['new_track', 'replace'], 'description': 'new_track (default; the source '
            'still plays) or replace (the source is muted)'},
        'tail': {'type': 'boolean', 'description': 'run on until silent (up to 10 s); default true without a span'},
        'name': {'type': 'string', 'maxLength': 64},
        'job': {'type': 'string', 'description': 'a job id a call answered "rendering" with: its result'},
      },
      'additionalProperties': false,
    });
