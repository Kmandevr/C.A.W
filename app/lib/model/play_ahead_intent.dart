// The app's play-ahead intent (docs/engine.md "Play-ahead"): who holds which tracks live (a finger on a track's controls, a held key, an armed or monitored input, an automation write), which devices a page works on, and one-shot touches before an edit, sent to the engine so a value lands soon with the live render's bits.
import '../engine/engine.dart';
import 'mixer_fx.dart' show masterLayerId;

/// Holds and one-shot touches for the engine's play-ahead (caw_engine_play_ahead_intent). Each owner (a page's
/// State, a pointer, the recorder) holds a set of tracks; the engine counts the holds, so one owner letting go
/// never releases another's. Tracks only: the master and unknown ids are passed over by the engine.
class PlayAheadIntent {
  PlayAheadIntent(this._engine);

  final Engine? Function() _engine;
  final Map<Object, Set<String>> _held = {};
  final Map<Object, (String, int)> _heldDevices = {};

  /// Holds [layerId] for [owner] (beside what it already holds) until [release].
  void hold(Object owner, String layerId) => holdSet(owner, {...?_held[owner], layerId});

  /// Ends everything [owner] holds; a track may go ahead again a moment after (10 ms).
  void release(Object owner) {
    holdSet(owner, const {});
    holdDevice(owner, null, 0);
  }

  /// [owner] (a device page) now works on device [component] of [layerId] (as [Engine.setComponentParam] takes it;
  /// null: none): a track playing ahead alone stays ahead, that device's edits landing soon (API 52).
  void holdDevice(Object owner, String? layerId, int component) {
    if (layerId == masterLayerId) layerId = null;
    final had = _heldDevices[owner];
    final next = layerId == null ? null : (layerId, component);
    if (had == next) return;
    final e = _engine();
    if (next != null) e?.playAheadDeviceIntent(next.$1, next.$2, AheadIntent.hold);
    if (had != null) e?.playAheadDeviceIntent(had.$1, had.$2, AheadIntent.release);
    if (next == null) {
      _heldDevices.remove(owner);
    } else {
      _heldDevices[owner] = next;
    }
  }

  /// Ends what every owner [which] names holds (the previews, when every note is off).
  void releaseWhere(bool Function(Object owner) which) {
    for (final o in [for (final o in _held.keys) if (which(o)) o]) {
      release(o);
    }
  }

  /// [owner] now holds exactly [layerIds]: the new ones are held, the ones it no longer names released.
  void holdSet(Object owner, Set<String> layerIds) {
    if (layerIds.contains(masterLayerId)) layerIds = {...layerIds}..remove(masterLayerId);
    final had = _held[owner] ?? const <String>{};
    if (had.length == layerIds.length && had.containsAll(layerIds)) return;
    final e = _engine();
    for (final id in layerIds) {
      if (!had.contains(id)) e?.playAheadIntent(id, AheadIntent.hold);
    }
    for (final id in had) {
      if (!layerIds.contains(id)) e?.playAheadIntent(id, AheadIntent.release);
    }
    if (layerIds.isEmpty) {
      _held.remove(owner);
    } else {
      _held[owner] = Set.of(layerIds);
    }
  }

  /// The engine was replaced: it hears every hold the app has now (the old one's counts went with it).
  void resend() {
    final e = _engine();
    if (e == null) return;
    for (final ids in _held.values) {
      for (final id in ids) {
        e.playAheadIntent(id, AheadIntent.hold);
      }
    }
    for (final (id, component) in _heldDevices.values) {
      e.playAheadDeviceIntent(id, component, AheadIntent.hold);
    }
  }

  /// A one-shot touch: an edit to [layerId]'s instrument or inserts is about to reach the engine.
  void edit(String? layerId) {
    if (layerId != null && layerId != masterLayerId) _engine()?.playAheadIntent(layerId, AheadIntent.edit);
  }

  /// A one-shot touch before an edit to device [component] of [layerId] (as [Engine.setComponentParam] takes it).
  void editDevice(String? layerId, int component) {
    if (layerId != null && layerId != masterLayerId) _engine()?.playAheadDeviceIntent(layerId, component, AheadIntent.edit);
  }

  /// The tracks held now, by any owner, and the devices (tests).
  Set<String> get held => {for (final s in _held.values) ...s};
  Set<(String, int)> get heldDevices => {..._heldDevices.values};
}
