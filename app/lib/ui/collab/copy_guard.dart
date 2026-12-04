// The copy rule at the doors out of the app: export, export project, music video, save as template and duplicate say
// why they are off while a session-only copy is open (collab/rights.dart), instead of doing it.
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/collab/rights.dart';

/// True (and a one-line notice shown) when [state]'s open project is a session-only copy this device may not keep.
bool refuseSessionCopy(BuildContext context, AppState state) {
  if (state.mayKeepProject) return false;
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(const SnackBar(key: ValueKey('session-only-notice'), content: Text(sessionOnlyReason)));
  return true;
}
