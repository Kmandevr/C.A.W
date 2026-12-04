// The session roles' names and what each may do, in the sheet's words.
import 'package:caw_collab/caw_collab.dart';

import '../../model/collab/session.dart';

String roleLabel(Role r) => switch (r) {
      Role.owner => 'Owner',
      Role.collaborator => 'Collaborator',
      Role.worker => 'Worker',
      Role.viewer => 'Viewer',
    };

/// What a role may do, one line.
String roleSummary(Role r) => switch (r) {
      Role.owner => 'Everything, including who may do what.',
      Role.collaborator => 'Edits everything; can\'t change access or publish.',
      Role.worker => 'Listens, and edits only the tracks assigned to them (with none assigned, a viewer).',
      Role.viewer => 'Listens and watches; changes nothing.',
    };

String memberRoleLabel(MemberRole? r) => switch (r) {
      MemberRole.owner => 'Owner',
      MemberRole.collaborator => 'Collaborator',
      MemberRole.worker => 'Worker',
      MemberRole.viewer => 'Viewer',
      MemberRole.custom => 'Custom',
      null => 'Member',
    };

/// The role presets as choices for a segmented button.
List<(Role, String)> get roleChoices => [for (final r in givableRoles) (r, roleLabel(r))];
