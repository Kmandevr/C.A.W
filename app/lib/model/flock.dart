// Flock (org.caw.flock, docs/engine.md "Flock"): the sample its grains read, kept as the instrument entry's state ({"path": ...}), and the built-in tones it plays without one.
import 'dart:convert';

import 'app_state.dart';
import 'audio_clips.dart' show cleanAssetId;
import 'project.dart';

const flockComponentId = 'org.caw.flock';

/// The built-in tones in `builtin` order (engine/src/builtin_flock.cpp).
const flockTones = ['Strings', 'Glass', 'Breath', 'Choir'];

/// The engine's limit on the path (bytes of UTF-8).
const flockMaxPath = 4096;

/// The engine's limit on Flock's state (bytes of JSON; `kMaxStateBytes` in engine/src/builtin_flock.h).
const flockMaxStateBytes = 16384;

/// A Flock state (base64 of the engine's JSON) read as the engine reads it, at the engine's sizes: the sample's path
/// (null: none) and its content id; null when Dart can't read all of it (not base64, over the engine's limit, not
/// strict UTF-8, not a JSON object, or a path that isn't a string the engine takes), so its path is unknown.
({String? path, String? asset})? readFlockState(String? state) {
  if (state == null || state.isEmpty) return (path: null, asset: null);
  if (state.length > (flockMaxStateBytes + 2) ~/ 3 * 4) return null;
  try {
    final bytes = base64Decode(state);
    if (bytes.length > flockMaxStateBytes) return null;
    final j = jsonDecode(utf8.decode(bytes));
    if (j is! Map) return null;
    final p = j['path'];
    if (p != null && (p is! String || utf8.encode(p).length > flockMaxPath)) return null;
    return (path: p is String && p.isNotEmpty ? p : null, asset: cleanAssetId(j['asset']));
  } catch (_) {
    return null;
  }
}

/// The sample a Flock entry's state names, or null (none, or a state Dart can't read: [readFlockState]).
String? flockSampleOf(ComponentUseDoc use) => use.id == flockComponentId ? readFlockState(use.state)?.path : null;

/// Whether a Flock entry's state may name a file Dart can't see (a state [readFlockState] can't read).
bool flockStateUnknown(ComponentUseDoc use) => use.id == flockComponentId && readFlockState(use.state) == null;

/// The sha256 a Flock entry's state records for its sample (G8), or null (none, or not hashed yet).
String? flockAssetOf(ComponentUseDoc use) {
  if (use.id != flockComponentId) return null;
  final s = readFlockState(use.state);
  return s?.path == null ? null : s!.asset;
}

/// The state naming [path] (null: none), base64 of the engine's JSON, with [assetId] (the file's sha256) beside the
/// path when known (the engine reads `path` only).
String flockStateFor(String? path, {String? assetId}) => base64Encode(utf8.encode(jsonEncode(
    path == null || path.isEmpty ? const <String, Object>{} : {'path': path, 'asset': ?assetId})));

extension FlockEdit on AppState {
  /// The sample [layer]'s Flock reads (null: a built-in tone, or the instrument isn't Flock).
  String? flockSample(LayerDoc layer) {
    final use = layer.instrument;
    return use == null ? null : flockSampleOf(use);
  }

  /// Makes [path] (null: none, so the built-in tone plays) the sample of [layer]'s Flock, and with [tone] picks the
  /// built-in tone too: one undo step; the project update loads it in the engine (`flock::applyProjectState`). False
  /// when the instrument isn't Flock or the path is too long for the engine.
  bool setFlockSample(LayerDoc layer, String? path, {int? tone}) {
    final use = layer.instrument;
    if (use == null || use.id != flockComponentId) return false;
    if (path != null && utf8.encode(path).length > flockMaxPath) return false;
    endUndoStep();
    editLayer(layer, (_) {
      use.state = flockStateFor(path);
      if (tone != null) use.params['builtin'] = tone.clamp(0, flockTones.length - 1).toDouble();
      use.stateVersion = 1;
    });
    endUndoStep();
    layerValueTick(layer.id).value++;
    return true;
  }
}
