// Tags on the effect browser's devices: the ones a plug-in's format declares (one mapping table) and the user's own, kept app-wide in `plugin-tags.json`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' show StringCharacters;

import 'app_state.dart';
import 'plugin_discovery.dart';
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
/// name and kind as [pluginGroupKey] makes it ("plugin:acme|delay|e"), so its CLAP, VST3 and LV2 versions share
/// their tags and a rescan keeps them. A file not loaded yet has that key when its VST3 moduleinfo.json names one
/// audio class with its vendor and kind; otherwise its row key, until it loads ([PluginTags.adopt]). A loaded
/// plug-in without a vendor keeps its row key (`plugin:<component id>`).
String tagKeyOfBuiltin(String componentId) => 'native:$componentId';
String tagKeyOfPlugin(PluginEntry p) {
  if (p.instrument != null) {
    final key = pluginGroupKey(PluginVersion(
        id: p.componentId ?? '', name: p.name, vendor: p.vendor, format: p.file.format, instrument: p.instrument!));
    if (key != null) return 'plugin:$key';
  }
  return p.key;
}

/// The key [f]'s row has before it is loaded (what [tagKeyOfPlugin] gives its file row).
String tagKeyOfFile(PluginFile f) =>
    tagKeyOfPlugin(PluginEntry(name: f.displayName, file: f, instrument: f.instrumentHint, vendor: f.vendorHint));

/// What [PluginTags.add] did.
enum TagAdd {
  added,
  empty,
  duplicate,
  /// The device has [PluginTags.maxTags].
  full,
  /// No room: too many devices with tags, a key over [PluginTags.maxKeyLength] or the file at its size.
  noRoom,
}

/// The user's tags, and the format tags they hid, by [tagKeyOfBuiltin] / [tagKeyOfPlugin] key. App-private JSON
/// `plugin-tags.json`: {"v": 1, "user": {key: [tag]}, "hidden": {key: [tag]}}, read as untrusted data with limits
/// (a damaged file starts empty). An edit keeps the same limits, and the file at most [maxFileBytes]; the read cap
/// is twice that, so what the app wrote (merged with edits made before it was read) always reads back.
class PluginTags {
  PluginTags(this.file);
  final File? file;
  static const maxKeys = 2000, maxTags = 16, maxLength = 32, maxKeyLength = 400, maxFileBytes = 1024 * 1024;
  final Map<String, List<String>> user = {}, hidden = {};
  Future<void>? _loading;
  Future<void> _saving = Future.value();

  /// Reads the file once. Edits made before it ends are kept (merged after what the file holds).
  Future<void> load() => _loading ??= () async {
        try {
          final f = file;
          if (f == null || !await f.exists() || await f.length() > 2 * maxFileBytes) return;
          final j = jsonDecode(await f.readAsString());
          if (j is! Map) return;
          void read(Object? m, Map<String, List<String>> into) {
            if (m is! Map) return;
            final kept = <String, List<String>>{};
            for (final MapEntry(:key, :value) in m.entries) {
              if (kept.length >= maxKeys) break;
              if (key is! String || key.length > maxKeyLength || value is! List) continue;
              final tags = <String>[];
              for (final t in value.whereType<String>()) {
                final c = clean(t);
                if (c != null && !tags.any((o) => o.toLowerCase() == c.toLowerCase())) tags.add(c);
                if (tags.length >= maxTags) break;
              }
              if (tags.isNotEmpty) kept[key] = tags;
            }
            // Edits made while the file was being read come after its tags.
            for (final MapEntry(:key, :value) in into.entries) {
              final tags = [...?kept[key]];
              for (final t in value) {
                if (tags.length < maxTags && !tags.any((o) => o.toLowerCase() == t.toLowerCase())) tags.add(t);
              }
              if (kept.containsKey(key) || kept.length < maxKeys) kept[key] = tags;
            }
            into
              ..clear()
              ..addAll(kept);
          }
          read(j['user'], user);
          read(j['hidden'], hidden);
          if (_size() > maxFileBytes) {
            // The file and the edits made before it was read don't fit together: the file wins.
            user.clear();
            hidden.clear();
            read(j['user'], user);
            read(j['hidden'], hidden);
          }
        } catch (_) {
          // An unreadable file starts empty.
        }
      }();

  /// [text] as a tag: control characters dropped, spaces trimmed and folded, at most [maxLength] characters (never
  /// splitting one; and at most four UTF-16 units each on average); null when empty.
  static String? clean(String text) {
    final t = text.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim().replaceAll(RegExp(r'\s+'), ' ');
    if (t.isEmpty) return null;
    final out = StringBuffer();
    for (final c in t.characters.take(maxLength)) {
      if (out.length + c.length > maxLength * 4) break;
      out.write(c);
    }
    final cut = out.toString().trimRight();
    return cut.isEmpty ? null : cut;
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

  /// Whether [map] may take [tags] under [key] within the limits (with the file under [maxFileBytes]).
  bool _fits(Map<String, List<String>> map, String key, List<String> tags) {
    if (key.length > maxKeyLength || tags.length > maxTags) return false;
    if (!map.containsKey(key) && map.length >= maxKeys) return false;
    final before = map[key];
    map[key] = tags;
    final size = utf8.encode(_text()).length;
    before == null ? map.remove(key) : map[key] = before;
    return size <= maxFileBytes;
  }

  /// Adds [text] as a tag of [key].
  TagAdd add(String key, String text) {
    final t = clean(text);
    if (t == null) return TagAdd.empty;
    final tags = userOf(key);
    if (tags.any((o) => o.toLowerCase() == t.toLowerCase())) return TagAdd.duplicate;
    if (tags.length >= maxTags) return TagAdd.full;
    final next = [...tags, t];
    if (!_fits(user, key, next)) return TagAdd.noRoom;
    user[key] = next;
    _save();
    return TagAdd.added;
  }

  void remove(String key, String tag) {
    if (!user.containsKey(key)) return;
    final tags = [...userOf(key)]..removeWhere((o) => o.toLowerCase() == tag.toLowerCase());
    tags.isEmpty ? user.remove(key) : user[key] = tags;
    _save();
  }

  /// Hides or shows again one of [key]'s format tags (those can't be deleted: the format says them); false when
  /// there is no room to hide it.
  bool setHidden(String key, String tag, bool hide) {
    final tags = [...hiddenOf(key)]..removeWhere((o) => o.toLowerCase() == tag.toLowerCase());
    if (hide) {
      final t = clean(tag);
      if (t == null) return false;
      tags.add(t);
      if (!_fits(hidden, key, tags)) return false;
    }
    tags.isEmpty ? hidden.remove(key) : hidden[key] = tags;
    _save();
    return true;
  }

  /// Moves the tags kept under a file's key before it loaded to the keys of the plug-ins it turned out to hold, so a
  /// tag set before a load stays. [entries]: the library's rows. Its file key ([pluginFileKey]) is its own and moves;
  /// its moduleinfo.json key ([tagKeyOfFile]) moves only when no row still has it (else another copy of the plug-in,
  /// or its CLAP version, keeps it) and is copied to a plug-in with no tags yet. A move that would take the file
  /// over [maxFileBytes] is left for later.
  void adopt(Iterable<PluginEntry> entries) {
    final current = {for (final e in entries) tagKeyOfPlugin(e)};
    final byFile = <PluginFile, Set<String>>{};
    for (final e in entries) {
      if (e.componentId != null) (byFile[e.file] ??= {}).add(tagKeyOfPlugin(e));
    }
    var changed = false;
    for (final MapEntry(key: f, value: keys) in byFile.entries) {
      for (final old in {pluginFileKey(f.path), tagKeyOfFile(f)}.difference(keys)) {
        final shared = current.contains(old);
        if (!user.containsKey(old) && !hidden.containsKey(old)) continue;
        final before = (Map.of(user), Map.of(hidden));
        var did = false;
        for (final map in [user, hidden]) {
          final from = map[old];
          if (from == null) continue;
          if (!shared) map.remove(old);
          for (final k in keys) {
            if (shared && map.containsKey(k)) continue;
            final tags = [...?map[k]];
            for (final t in from) {
              if (tags.length < maxTags && !tags.any((o) => o.toLowerCase() == t.toLowerCase())) tags.add(t);
            }
            if (map.containsKey(k) || map.length < maxKeys) map[k] = tags;
          }
          did = true;
        }
        if (did && _size() > maxFileBytes) {
          user
            ..clear()
            ..addAll(before.$1);
          hidden
            ..clear()
            ..addAll(before.$2);
          did = false;
        }
        changed |= did;
      }
    }
    if (changed) _save();
  }

  int _size() => utf8.encode(_text()).length;

  /// The pending write, for tests.
  Future<void> get saved => _saving.catchError((_) {});

  String _text() => jsonEncode({'v': 1, 'user': user, 'hidden': hidden});

  /// Writes after the file has been read (so an early edit neither is overwritten nor drops what the file held).
  void _save() {
    final f = file;
    if (f == null) return;
    _saving = _saving.catchError((_) {}).then((_) => load()).then((_) async {
      final text = _text();
      // Never a file the read would refuse (the limits above keep it under; this is the last guard).
      if (utf8.encode(text).length > maxFileBytes) return;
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
