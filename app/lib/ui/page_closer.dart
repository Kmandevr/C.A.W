// Esc closes the page in front when it is one of the closable pages (Settings, the theme editor, Export, a device editor, the full-screen piano roll, the project library, the Build tools); the mouse's Back button and Alt+Left go back one step (back_dispatcher.dart).
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'back_dispatcher.dart';
import 'pointer_input.dart';

/// The settings a closable page's route is pushed with: Esc or the mouse's Back button pops it while it is in front.
const closablePage = RouteSettings(name: 'caw-closable-page');

/// Follows the app navigator's routes, so [PageCloser] knows which one is in front.
class PageCloserObserver extends NavigatorObserver {
  final List<Route<dynamic>> _routes = [];

  /// The route in front, or null.
  Route<dynamic>? get top => _routes.lastOrNull;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _routes.add(route);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _routes.remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => _routes.remove(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (newRoute == null) return;
    if (i < 0) {
      _routes.add(newRoute);
    } else {
      _routes[i] = newRoute;
    }
  }

  /// Pops the route in front if it is a closable page; true when it did.
  bool closeTop() {
    final r = top;
    if (r == null || r.settings.name != closablePage.name || !r.isCurrent) return false;
    r.navigator?.maybePop();
    return true;
  }
}

/// Wraps the app's navigator (MaterialApp's builder). A key event nothing under it handled: Esc closes a closable page
/// in front. The mouse's Back button and Alt+Left go back one step through [observer] when it is a [BackDispatcher]
/// (only a closable page closes otherwise); Android's system Back reaches the dispatcher through the navigator.
class PageCloser extends StatelessWidget {
  const PageCloser({super.key, required this.observer, required this.child});
  final PageCloserObserver observer;
  final Widget child;

  void _back() {
    final o = observer;
    o is BackDispatcher ? o.back() : o.closeTop();
  }

  KeyEventResult _key(KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      return observer.closeTop() ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    final k = HardwareKeyboard.instance;
    if (e.logicalKey == LogicalKeyboardKey.arrowLeft && k.isAltPressed && !k.isControlPressed && !k.isShiftPressed &&
        !k.isMetaPressed) {
      _back();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final o = observer;
    final body = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        if (isMousePointer(e.kind) && e.buttons & kBackMouseButton != 0) _back();
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, e) => _key(e),
        child: child,
      ),
    );
    return o is BackDispatcher ? BackScope(dispatcher: o, child: body) : body;
  }
}
