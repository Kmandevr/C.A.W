// Tags on the effect browser's devices: the ones a plug-in's format declares (one mapping table) and the user's own, kept app-wide in `plugin-tags.json`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'app_state.dart';
import 'plugin_library.dart';
import 'plugin_versions.dart';

/// The words plug-in formats use to say what a plug-in is, each mapped to the tag the browser shows (the built-ins'
/// own words where one fits: "EQ", "Reverb", "Drums"); a word mapped to null says nothing worth a tag. Keys are
/// [formatTagWord]s. Sources, read 2026-12-10 from the copies the engine builds against:
/// - VST3 sub categories (`pluginterfaces/vst/ivstaudioprocessor.h`, PlugType): "Fx|Delay", "Instrument|Drum", ...;
///   moduleinfo.json lists them one per entry ("Fx", "Delay").
/// - LV2 plug-in classes (`lv2/core.lv2/lv2core.ttl`): `lv2:ReverbPlugin`, `lv2:ParaEQPlugin`, ...
/// - CLAP features (`clap/plugin-features.h`, CLAP 1.2.9): "reverb", "drum-machine", "pitch-correction", ...
const Map<String, String?> formatTagWords = {
  // Effects by what they do.
  'delay': 'Delay',
  'reverb': 'Reverb',
  'distortion': 'Distortion',
  'waveshaper': 'Distortion',
  'amplifier': 'Amp',
  'dynamics': 'Dynamics',
  'compressor': 'Compressor',
  'expander': 'Expander',
  'gate': 'Gate',
  'limiter': 'Limiter',
  'transientshaper': 'Transient',
  'deesser': 'De-esser',
  'envelope': 'Envelope',
  'eq': 'EQ',
  'equalizer': 'EQ',
  'paraeq': 'EQ',
  'multieq': 'EQ',
  'filter': 'Filter',
  'lowpass': 'Filter',
  'highpass': 'Filter',
  'bandpass': 'Filter',
  'allpass': 'Filter',
  'comb': 'Comb filter',
  'modulation': 'Modulation',
  'modulator': 'Modulation',
  'chorus': 'Chorus',
  'flanger': 'Flanger',
  'phaser': 'Phaser',
  'tremolo': 'Tremolo',
  'pitch': 'Pitch',
  'pitchshift': 'Pitch',
  'pitchshifter': 'Pitch',
  'frequencyshifter': 'Frequency shift',
  'pitchcorrection': 'Pitch correction',
  'granular': 'Granular',
  'glitch': 'Glitch',
  'spectral': 'Spectral',
  'phasevocoder': 'Spectral',
  'restoration': 'Clean-up',
  'spatial': 'Stereo',
  'surround': 'Surround',
  'ambisonic': 'Surround',
  'ambisonics': 'Surround',
  'analyzer': 'Analyzer',
  'analyser': 'Analyzer',
  'notedetector': 'Analyzer',
  'tools': 'Utility',
  'utility': 'Utility',
  'mixer': 'Mixing',
  'mixing': 'Mixing',
  'mastering': 'Mastering',
  'channelstrip': 'Channel strip',
  'multieffects': 'Multi-effects',
  'generator': 'Generator',
  'oscillator': 'Generator',
  'noteeffect': 'MIDI',
  'midi': 'MIDI',
  // What a tool is for (VST3 "Fx|Bass", ...).
  'bass': 'Bass',
  'drums': 'Drums',
  'guitar': 'Guitar',
  'vocals': 'Vocals',
  // Instruments.
  'instrument': 'Instrument',
  'synth': 'Synth',
  'synthesizer': 'Synth',
  'sampler': 'Sampler',
  'drum': 'Drums',
  'drummachine': 'Drums',
  'piano': 'Piano',
  // Words that say nothing a listener would search for.
  'fx': null,
  'audioeffect': null,
  'plugin': null,
  'external': null,
  'network': null,
  'microphone': null,
  'onlyrt': null,
  'mono': null,
  'stereo': null,
  'updownmix': null,
  'converter': null,
  'function': null,
  'constant': null,
  'simulator': null,
};

/// [word] as a [formatTagWords] key: lower case with spaces, hyphens and other marks gone, an LV2 class's prefix
/// ("lv2:", the full URI) and "Plugin" ending dropped ("http://lv2plug.in/ns/lv2core#ParaEQPlugin" → "paraeq").
String formatTagWord(String word) {
  var w = word.trim();
  final hash = w.lastIndexOf('#'), colon = w.lastIndexOf(':');
  final cut = hash > colon ? hash : colon;
  if (cut >= 0) w = w.substring(cut + 1);
  w = w.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
  if (w.length > 'plugin'.length && w.endsWith('plugin')) w = w.substring(0, w.length - 'plugin'.length);
  return w;
}

/// The tags [words] declare (VST3 sub categories, whole or "|"-joined; LV2 classes; CLAP features), each once, in
/// the order they first come; an unknown word adds none.
List<String> formatTags(Iterable<String> words) {
  final out = <String>[];
  for (final w in words) {
    for (final part in w.split('|')) {
      final tag = formatTagWords[formatTagWord(part)];
      if (tag != null && !out.contains(tag)) out.add(tag);
    }
  }
  return out;
}

/// The tags [p]'s own format declares, as far as the app knows them: a VST3 class's sub categories (from
/// moduleinfo.json, read without loading it). An LV2 bundle's classes and a CLAP plug-in's features are read by the
/// engine only and not yet passed to the app, so those formats get none here.
List<String> pluginFormatTags(PluginEntry p) => formatTags(p.categories);

/// The key a device's tags are kept under: a built-in's component id ("native:org.caw.reverb"); a plug-in's vendor,
/// name and kind as [pluginGroupKey] makes it, so its CLAP, VST3 and LV2 versions share their tags and a rescan
/// keeps them; a plug-in whose vendor isn't known yet (a file not loaded), its row key.
String tagKeyOfBuiltin(String componentId) => 'native:$componentId';
String tagKeyOfPlugin(PluginEntry p) {
  if (p.componentId != null && p.instrument != null) {
    final key = pluginGroupKey(PluginVersion(
        id: p.componentId!, name: p.name, vendor: p.vendor, format: p.file.format, instrument: p.instrument!));
    if (key != null) return 'plugin:$key';
  }
  return p.key;
}

/// The user's tags, and the format tags they hid, by [tagKeyOfBuiltin] / [tagKeyOfPlugin] key. App-private JSON
/// `plugin-tags.json`: {"v": 1, "user": {key: [tag]}, "hidden": {key: [tag]}}, read as untrusted data with limits
/// (a damaged file starts empty).
class PluginTags {
  PluginTags(this.file);
  final File? file;
  static const maxKeys = 2000, maxTags = 16, maxLength = 32, maxKeyLength = 400;
  final Map<String, List<String>> user = {}, hidden = {};
  Future<void>? _loading;
  Future<void> _saving = Future.value();

  Future<void> load() => _loading ??= () async {
        try {
          final f = file;
          if (f == null || !await f.exists() || await f.length() > 1024 * 1024) return;
          final j = jsonDecode(await f.readAsString());
          if (j is! Map) return;
          void read(Object? m, Map<String, List<String>> into) {
            if (m is! Map) return;
            for (final MapEntry(:key, :value) in m.entries.take(maxKeys)) {
              if (key is! String || key.length > maxKeyLength || value is! List) continue;
              final tags = {for (final t in value.whereType<String>()) ?clean(t)}.take(maxTags).toList();
              if (tags.isNotEmpty) into[key] = tags;
            }
          }
          read(j['user'], user);
          read(j['hidden'], hidden);
        } catch (_) {
          // An unreadable file starts empty.
        }
      }();

  /// [text] as a tag: trimmed, control characters dropped, at most [maxLength] characters; null when empty.
  static String? clean(String text) {
    final t = text.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim().replaceAll(RegExp(r'\s+'), ' ');
    if (t.isEmpty) return null;
    return t.length > maxLength ? t.substring(0, maxLength).trimRight() : t;
  }

  List<String> userOf(String key) => user[key] ?? const [];
  List<String> hiddenOf(String key) => hidden[key] ?? const [];

  /// The tags shown for [key]: its [formatTags] the user hasn't hidden, then the user's own.
  List<String> shown(String key, List<String> formatTags) {
    final hide = hiddenOf(key).map((t) => t.toLowerCase()).toSet();
    final out = [for (final t in formatTags) if (!hide.contains(t.toLowerCase())) t];
    for (final t in userOf(key)) {
      if (!out.any((o) => o.toLowerCase() == t.toLowerCase())) out.add(t);
    }
    return out;
  }

  /// Adds [text] as a tag of [key]; false when it is empty, there already, or [key] has [maxTags].
  bool add(String key, String text) {
    final t = clean(text);
    final tags = user[key] ?? [];
    if (t == null || tags.length >= maxTags || tags.any((o) => o.toLowerCase() == t.toLowerCase())) return false;
    if (!user.containsKey(key) && user.length >= maxKeys) return false;
    user[key] = [...tags, t];
    _save();
    return true;
  }

  void remove(String key, String tag) {
    final tags = [...userOf(key)]..removeWhere((o) => o.toLowerCase() == tag.toLowerCase());
    tags.isEmpty ? user.remove(key) : user[key] = tags;
    _save();
  }

  /// Hides or shows again one of [key]'s format tags (those can't be deleted: the format says them).
  void setHidden(String key, String tag, bool hide) {
    final tags = [...hiddenOf(key)]..removeWhere((o) => o.toLowerCase() == tag.toLowerCase());
    if (hide) {
      if (tags.length >= maxTags || (!hidden.containsKey(key) && hidden.length >= maxKeys)) return;
      tags.add(tag);
    }
    tags.isEmpty ? hidden.remove(key) : hidden[key] = tags;
    _save();
  }

  /// The pending write, for tests.
  Future<void> get saved => _saving.catchError((_) {});

  void _save() {
    final f = file;
    if (f == null) return;
    final text = jsonEncode({'v': 1, 'user': user, 'hidden': hidden});
    _saving = _saving.catchError((_) {}).then((_) async {
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(f.path);
    });
    unawaited(_saving.catchError((_) {}));
  }
}

final Expando<PluginTags> _tags = Expando('plugin tags');

extension PluginTagsState on AppState {
  PluginTags get pluginTags => _tags[this] ??=
      PluginTags(settings.dir == null ? null : File('${settings.dir!.path}${Platform.pathSeparator}plugin-tags.json'));
}
