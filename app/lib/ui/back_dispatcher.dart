// Back, one step at a time: Android's system Back (button and predictive gesture), the mouse's Back button and Alt+Left all go through BackDispatcher; screens register the modes Back leaves with BackStep.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../platform/app_task.dart';
import 'page_closer.dart';

/// What one Back did (tests read it).
enum BackDone {
  /// Closed a menu, sheet or dialog in front (a popup route, or a menu or drawer kept in the page's local history).
  closed,

  /// Left a mode a screen registered with [BackStep] (Select mode, a subfolder, the focus view).
  mode,

  /// Took the focus off a text field.
  unfocused,

  /// Popped the page in front.
  page,

  /// Went back to the section the user came from ([BackDispatcher.root]).
  section,

  /// Nothing was left: the app went behind the others ([AppTask]).
  background,
}

/// The app's one Back handler; screens in the frame take part only through [BackStep], never a PopScope of their own
/// (the frame's route always refuses the system's pop, so a PopScope there would run alongside the dispatcher). It follows the navigator's routes ([PageCloserObserver]) and gives every page route a
/// pop entry, so Android's system Back reaches [back] whenever a page has a step to take before it pops, and always on
/// the first page (the frame), where the system would otherwise finish the activity. A Back goes, in order:
/// 1. a popup route (menu, sheet, dialog) or a local-history entry (a held menu, a drawer) closes;
/// 2. the newest active [BackStep] in the page in front leaves its mode;
/// 3. a focused text field in that page lets go of the focus;
/// 4. a page above the first pops (its own PopScope can still keep it, e.g. to ask about unsaved work, and is then
///    the one that answers);
/// 5. [root] goes back a section;
/// 6. the app goes to the background ([AppTask.toBackground]; a desktop window stays).
class BackDispatcher extends PageCloserObserver {
  BackDispatcher({this.fixedTask});

  /// The background step's platform (tests pass a fake); [AppTask.current] otherwise.
  final AppTask? fixedTask;

  AppTask get task => fixedTask ?? AppTask.current;

  /// The frame's last step before the background: back to the previous section (shell.dart); true when it went.
  bool Function()? root;

  final List<_BackStepState> _steps = [];
  final Map<Route<dynamic>, _RouteBack> _entries = {};
  bool _running = false;

  /// Takes one step back (see the class comment).
  BackDone back() {
    if (_running) return BackDone.mode;
    _running = true;
    try {
      return _back();
    } finally {
      _running = false;
    }
  }

  BackDone _back() {
    final r = top;
    final nav = r?.navigator;
    if (r is PopupRoute) {
      unawaited(nav?.maybePop());
      return BackDone.closed;
    }
    if (r is ModalRoute && r.willHandlePopInternally) {
      nav?.pop(); // the local-history entry goes; the route stays
      return BackDone.closed;
    }
    for (final s in _steps.reversed) {
      if (s.applies(r)) {
        s.widget.onBack();
        return BackDone.mode;
      }
    }
    if (_unfocusText(r)) return BackDone.unfocused;
    if (r != null && !r.isFirst && nav != null) {
      unawaited(nav.maybePop());
      return BackDone.page;
    }
    if (root?.call() ?? false) return BackDone.section;
    unawaited(task.toBackground());
    return BackDone.background;
  }

  static bool _unfocusText(Route<dynamic>? r) {
    final node = FocusManager.instance.primaryFocus;
    final c = node?.context;
    if (node == null || c == null || !c.mounted) return false;
    if (c.widget is! EditableText && c.findAncestorStateOfType<EditableTextState>() == null) return false;
    // In the page in front: under its subtree (a walk up that adds no dependency to the field).
    if (r is ModalRoute) {
      final page = r.subtreeContext;
      var inside = false;
      c.visitAncestorElements((e) => !(inside = identical(e, page)));
      if (!inside) return false;
    }
    node.unfocus();
    return true;
  }

  void _add(_BackStepState s) {
    _steps.add(s);
    _sync();
  }

  void _remove(_BackStepState s) {
    _steps.remove(s);
    _sync();
  }

  /// Whether each page lets the system pop it straight away: the first page never does (Back there is ours), the
  /// others only while no step of theirs is active.
  void _sync() {
    for (final MapEntry(key: route, value: entry) in _entries.entries) {
      entry.canPop.value = !route.isFirst && !_steps.any((s) => s.applies(route));
    }
  }

  void _attach(Route<dynamic> route) {
    if (route is! ModalRoute || route is PopupRoute || _entries.containsKey(route)) return;
    final entry = _RouteBack(this);
    _entries[route] = entry;
    route.registerPopEntry(entry);
    _sync();
  }

  void _detach(Route<dynamic> route) {
    final entry = _entries.remove(route);
    if (entry == null) return;
    if (route is ModalRoute) route.unregisterPopEntry(entry);
    entry.canPop.dispose();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _attach(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _detach(route);
    _sync();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    _detach(route);
    _sync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    if (oldRoute != null) _detach(oldRoute);
    if (newRoute != null) _attach(newRoute);
    _sync();
  }
}

/// A page's pop entry: while it says no, the navigator hands the system's Back to [BackDispatcher.back].
class _RouteBack extends PopEntry<Object?> {
  _RouteBack(this.dispatcher);
  final BackDispatcher dispatcher;
  final ValueNotifier<bool> canPop = ValueNotifier(false);

  @override
  ValueListenable<bool> get canPopNotifier => canPop;

  /// The navigator calls every pop entry on the route; only a refusal of this entry's own is the dispatcher's to
  /// answer. Another entry's refusal (a page's PopScope) is that page's: answering it too would take a second step,
  /// or loop forever on a page that keeps refusing.
  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (!didPop && !canPop.value) dispatcher.back();
  }
}

/// Puts [dispatcher] where [BackStep]s find it (PageCloser does, above the navigator).
class BackScope extends InheritedWidget {
  const BackScope({super.key, required this.dispatcher, required super.child});
  final BackDispatcher dispatcher;

  static BackDispatcher? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<BackScope>()?.dispatcher;

  @override
  bool updateShouldNotify(BackScope old) => old.dispatcher != dispatcher;
}

/// A mode Back leaves before its page pops or its section changes: while [active], and while its page is in front
/// and its section awake (a section behind another has its tickers off, frame_widgets.dart), Back runs [onBack].
class BackStep extends StatefulWidget {
  const BackStep({super.key, required this.active, required this.onBack, required this.child});
  final bool active;
  final VoidCallback onBack;
  final Widget child;

  @override
  State<BackStep> createState() => _BackStepState();
}

class _BackStepState extends State<BackStep> {
  BackDispatcher? _dispatcher;
  ModalRoute<dynamic>? _route;
  bool _awake = true;

  bool applies(Route<dynamic>? front) =>
      mounted && widget.active && _awake && (_route == null || _route == front);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final d = BackScope.maybeOf(context);
    _route = ModalRoute.of(context);
    _awake = TickerMode.valuesOf(context).enabled;
    if (d != _dispatcher) {
      _dispatcher?._remove(this);
      _dispatcher = d;
      d?._add(this);
    } else {
      d?._sync();
    }
  }

  @override
  void didUpdateWidget(BackStep old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) _dispatcher?._sync();
  }

  @override
  void dispose() {
    _dispatcher?._remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
