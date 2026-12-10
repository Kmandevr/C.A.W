// Finds installed CLAP, VST3 and LV2 plug-in files by listing folders (no plug-in code runs) and remembers what each file held.
import 'dart:convert';
import 'dart:io';

import '../engine/engine.dart' show PluginFormat;
import 'atomic_file.dart';

/// Where to look for each format's plug-ins.
typedef PluginRoots = ({List<String> clap, List<String> vst3, List<String> lv2});

/// The folders to look in on this platform. [appPlugins] is the app's own plug-ins folder (Android, where there is
/// no system one). Paths that don't exist are fine; the listing skips them.
///
/// **[Fact]** CLAP 1.2.9 `clap/entry.h`: Windows `%COMMONPROGRAMFILES%\CLAP` and
/// `%LOCALAPPDATA%\Programs\Common\CLAP`, Linux `~/.clap` and `/usr/lib/clap`, plus `CLAP_PATH` (separated by the
/// platform's path separator). **[Assumption]** VST3 on Windows: `%COMMONPROGRAMFILES%\VST3` (Steinberg's
/// documented folder); on Linux `~/.vst3`, `/usr/lib/vst3` and `/usr/local/lib/vst3`. **[Fact, lilv's meson.build
/// read 2026-12-10]** LV2's default path (lilv, the reference host): Linux `~/.lv2`, `/usr/local/lib/lv2` and
/// `/usr/lib/lv2`; Windows `%APPDATA%\LV2` and `%COMMONPROGRAMFILES%\LV2`; `LV2_PATH`, when set, replaces it.
/// Android: only [appPlugins] and `.clap` (VST3 has no Android format, and the Android engine has no LV2: AAP is
/// Android's); iOS and macOS: none (the engine loads no plug-in there).
PluginRoots pluginSearchFolders(
    {required String os, Map<String, String> env = const {}, String? appPlugins}) {
  String? v(String k) => (env[k] ?? '').isEmpty ? null : env[k];
  final clapPath = [
    for (final p in (v('CLAP_PATH') ?? '').split(os == 'windows' ? ';' : ':'))
      if (p.trim().isNotEmpty) p.trim(),
  ];
  final lv2Path = [
    for (final p in (v('LV2_PATH') ?? '').split(os == 'windows' ? ';' : ':'))
      if (p.trim().isNotEmpty) p.trim(),
  ];
  switch (os) {
    case 'windows':
      final common = v('COMMONPROGRAMFILES');
      final local = v('LOCALAPPDATA');
      final appData = v('APPDATA');
      return (
        clap: [?(common == null ? null : '$common\\CLAP'),
          ?(local == null ? null : '$local\\Programs\\Common\\CLAP'), ...clapPath],
        vst3: [?(common == null ? null : '$common\\VST3')],
        lv2: lv2Path.isNotEmpty ? lv2Path
            : [?(appData == null ? null : '$appData\\LV2'), ?(common == null ? null : '$common\\LV2')],
      );
    case 'linux':
      final home = v('HOME');
      return (
        clap: [?(home == null ? null : '$home/.clap'), '/usr/lib/clap', ...clapPath],
        vst3: [?(home == null ? null : '$home/.vst3'), '/usr/lib/vst3', '/usr/local/lib/vst3'],
        lv2: lv2Path.isNotEmpty ? lv2Path : [?(home == null ? null : '$home/.lv2'), '/usr/local/lib/lv2', '/usr/lib/lv2'],
      );
    case 'android':
      return (clap: [?appPlugins], vst3: const [], lv2: const []);
    default:
      return (clap: const [], vst3: const [], lv2: const []);
  }
}

/// One plug-in file found on disk: a `.clap` file, a `.vst3` bundle folder (or, on Windows, a legacy single file) or
/// an `.lv2` bundle folder (one holding a `manifest.ttl`).
class PluginFile {
  const PluginFile({required this.path, required this.format, required this.size, required this.modified,
      this.moduleName = '', this.classes = const []});
  final String path;
  final PluginFormat format;

  /// The file's size and modified time (milliseconds); for a bundle, the sum of its files' sizes and the newest time.
  /// What [PluginCache] checks to know the file is the one it remembered.
  final int size, modified;

  /// From a VST3 bundle's `Contents/Resources/moduleinfo.json` (untrusted, read with limits): its name and audio
  /// classes; empty for a CLAP file, an LV2 bundle (its Turtle is read by the engine only) or a bundle without a
  /// readable one.
  final String moduleName;
  final List<ModuleClass> classes;

  /// The file's name without its extension ("Surge XT" for `Surge XT.clap`).
  String get fileStem {
    final name = path.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty).lastOrNull ?? path;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  /// What the browser calls the file before it has been loaded: its one audio class's name, else the module's
  /// name, else the file's.
  String get displayName =>
      classes.length == 1 && classes.first.name.isNotEmpty ? classes.first.name : moduleName.isNotEmpty ? moduleName : fileStem;

  /// Who made it, from moduleinfo.json, when the file has one audio class; '' otherwise.
  String get vendorHint => classes.length == 1 ? classes.first.vendor : '';

  /// Whether it holds instruments, from moduleinfo.json: true when every class is one, false when none is, null when
  /// unknown (a CLAP file, a mixed or unreadable bundle).
  bool? get instrumentHint {
    if (classes.isEmpty) return null;
    final n = classes.where((c) => c.instrument).length;
    return n == classes.length ? true : n == 0 ? false : null;
  }
}

/// One audio class of a VST3 module (moduleinfo.json's "Classes" entry with Category "Audio Module Class").
class ModuleClass {
  const ModuleClass({required this.name, this.subCategories = const [], this.vendor = ''});
  final String name;

  /// Its "Vendor", else the module's "Factory Info" one; '' when neither is given.
  final String vendor;

  /// Its "Sub Categories" ("Fx", "Delay", "Instrument", "Synth", ...).
  final List<String> subCategories;
  bool get instrument => subCategories.any((s) => s.toLowerCase() == 'instrument');
}

/// Limits for listing folders: how deep, how many entries and how many plug-in files.
const pluginScanDepth = 4;
const pluginScanEntries = 20000;
const pluginScanFiles = 1000;
const moduleInfoMaxBytes = 512 * 1024;

/// Lists the plug-in files under [clapRoots], [vst3Roots] and [lv2Roots] (each searched to [maxDepth] folders deep,
/// links not followed, at most [maxEntries] entries and [maxFiles] files in all). Nothing is opened but directory
/// entries and a VST3 bundle's moduleinfo.json. [windows]: a single-file `.vst3` counts (the legacy Windows form).
/// An `.lv2` folder counts when it holds a `manifest.ttl` file (not a link).
Future<List<PluginFile>> discoverPluginFiles(
    {List<String> clapRoots = const [], List<String> vst3Roots = const [], List<String> lv2Roots = const [],
    bool? windows,
    int maxDepth = pluginScanDepth, int maxEntries = pluginScanEntries, int maxFiles = pluginScanFiles}) async {
  final onWindows = windows ?? Platform.isWindows;
  final out = <PluginFile>[];
  final seen = <String>{};
  var entries = 0;
  Future<void> walk(Directory dir, int depth, PluginFormat format) async {
    if (depth > maxDepth || entries >= maxEntries || out.length >= maxFiles) return;
    final List<FileSystemEntity> list;
    try {
      list = await dir.list(followLinks: false).toList();
    } on FileSystemException {
      return;  // missing or unreadable: nothing there
    }
    list.sort((a, b) => a.path.compareTo(b.path));
    for (final e in list) {
      if (++entries > maxEntries || out.length >= maxFiles) return;
      final lower = e.path.toLowerCase();
      if (e is Link) continue;
      if (format == PluginFormat.clap && lower.endsWith('.clap')) {
        if (e is File && seen.add(e.path)) {
          final f = await _fileEntry(e.path, format);
          if (f != null) out.add(f);
        }
        continue;  // a .clap folder (a macOS bundle) is not loaded here
      }
      if (format == PluginFormat.vst3 && lower.endsWith('.vst3')) {
        if (e is Directory && seen.add(e.path)) {
          out.add(await _bundleEntry(e, format));
        } else if (e is File && onWindows && seen.add(e.path)) {
          final f = await _fileEntry(e.path, format);
          if (f != null) out.add(f);
        }
        continue;  // never inside a bundle
      }
      if (format == PluginFormat.lv2 && lower.endsWith('.lv2')) {
        if (e is Directory && await _isLv2Bundle(e) && seen.add(e.path)) out.add(await _bundleEntry(e, format));
        continue;  // never inside a bundle
      }
      if (e is Directory) await walk(e, depth + 1, format);
    }
  }

  for (final r in clapRoots) {
    await walk(Directory(r), 1, PluginFormat.clap);
  }
  for (final r in vst3Roots) {
    await walk(Directory(r), 1, PluginFormat.vst3);
  }
  for (final r in lv2Roots) {
    await walk(Directory(r), 1, PluginFormat.lv2);
  }
  return out;
}

Future<bool> _isLv2Bundle(Directory bundle) async {
  final manifest = '${bundle.path}${Platform.pathSeparator}manifest.ttl';
  try {
    return await FileSystemEntity.type(manifest, followLinks: false) == FileSystemEntityType.file;
  } on FileSystemException {
    return false;
  }
}

/// The plug-in file at [path] as [discoverPluginFiles] would list it (a project's plug-in found again by its path),
/// or null when it is gone.
Future<PluginFile?> pluginFileAt(String path, PluginFormat format) async {
  if (await FileSystemEntity.isLink(path)) return null;
  if (format == PluginFormat.vst3 && await FileSystemEntity.isDirectory(path)) return _bundleEntry(Directory(path), format);
  if (format == PluginFormat.lv2) {
    return await FileSystemEntity.isDirectory(path) && await _isLv2Bundle(Directory(path))
        ? _bundleEntry(Directory(path), format)
        : null;
  }
  return await FileSystemEntity.isFile(path) ? _fileEntry(path, format) : null;
}

Future<PluginFile?> _fileEntry(String path, PluginFormat format) async {
  try {
    final s = await File(path).stat();
    return PluginFile(path: path, format: format, size: s.size, modified: s.modified.millisecondsSinceEpoch);
  } on FileSystemException {
    return null;
  }
}

// A VST3 or LV2 bundle: its files' total size and newest time (at most 256 entries, links skipped), and a VST3
// bundle's moduleinfo.json.
Future<PluginFile> _bundleEntry(Directory bundle, PluginFormat format) async {
  var size = 0, modified = 0, n = 0;
  try {
    final s = await bundle.stat();
    modified = s.modified.millisecondsSinceEpoch;
    await for (final e in bundle.list(recursive: true, followLinks: false)) {
      if (++n > 256) break;
      if (e is! File) continue;
      final s = await e.stat();
      size += s.size;
      if (s.modified.millisecondsSinceEpoch > modified) modified = s.modified.millisecondsSinceEpoch;
    }
  } on FileSystemException {
    // What could be read stands.
  }
  if (format != PluginFormat.vst3) return PluginFile(path: bundle.path, format: format, size: size, modified: modified);
  final sep = Platform.pathSeparator;
  final (name, classes) = await readModuleInfo(File('${bundle.path}${sep}Contents${sep}Resources${sep}moduleinfo.json'));
  return PluginFile(path: bundle.path, format: PluginFormat.vst3, size: size, modified: modified,
      moduleName: name, classes: classes);
}

/// A VST3 moduleinfo.json's module name and audio classes; ('', []) for a missing, oversized or malformed file.
/// Untrusted: at most [moduleInfoMaxBytes], 64 classes, names cut to 128 characters, control characters dropped.
/// **[Assumption]** Steinberg writes it as JSON that may carry trailing commas (JSON5-like); those are tolerated.
Future<(String, List<ModuleClass>)> readModuleInfo(File file) async {
  try {
    if (!await file.exists() || await file.length() > moduleInfoMaxBytes) return ('', const <ModuleClass>[]);
    return parseModuleInfo(await file.readAsString());
  } on FileSystemException {
    return ('', const <ModuleClass>[]);
  }
}

/// [readModuleInfo]'s parsing, for a text already read.
(String, List<ModuleClass>) parseModuleInfo(String text) {
  const none = ('', <ModuleClass>[]);
  if (text.length > moduleInfoMaxBytes) return none;
  Object? j;
  try {
    j = jsonDecode(text);
  } on FormatException {
    try {
      j = jsonDecode(text.replaceAllMapped(RegExp(r',(\s*[}\]])'), (m) => m[1]!));
    } on FormatException {
      return none;
    }
  }
  if (j is! Map) return none;
  final classes = <ModuleClass>[];
  final factory = j['Factory Info'];
  final factoryVendor = factory is Map ? cleanPluginText(factory['Vendor']) : '';
  final list = j['Classes'];
  if (list is List) {
    for (final c in list.take(64)) {
      if (c is! Map || c['Category'] != 'Audio Module Class') continue;
      final subs = c['Sub Categories'];
      final raw = subs is List ? subs : subs is String ? subs.split('|') : const [];
      classes.add(ModuleClass(
        name: cleanPluginText(c['Name']),
        vendor: switch (cleanPluginText(c['Vendor'])) { '' => factoryVendor, final v => v },
        subCategories: [for (final s in raw.take(16)) if (cleanPluginText(s) case final t when t.isNotEmpty) t],
      ));
    }
  }
  return (cleanPluginText(j['Name']), classes);
}

/// A name from untrusted data: a string, control characters dropped, at most [max] characters; '' otherwise.
String cleanPluginText(Object? v, {int max = 128}) {
  if (v is! String) return '';
  final s = v.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  return s.length > max ? s.substring(0, max) : s;
}

/// One plug-in a loaded file held, remembered so the browser can list it by name without loading anything.
class CachedPlugin {
  const CachedPlugin({required this.id, required this.name, this.vendor = '', this.role = '', this.instrument = false});
  final String id, name, vendor, role;
  final bool instrument;

  Map<String, Object> toJson() => {'id': id, 'name': name, 'vendor': vendor, 'role': role, 'instrument': instrument};
}

/// What each plug-in file held when it was last loaded, by path, with the size and modified time it had then: a file
/// whose size or time changed is stale (listed by its file again until it is loaded). App-private JSON
/// `plugin-cache.json`: {"v": 1, "files": {path: {"format", "size", "modified", "plugins": [{id, name, vendor, role,
/// instrument}]}}} ("vendor" since API 61; an older entry without it reads as ''). Read as untrusted data with limits
/// (a damaged file starts empty).
class PluginCache {
  PluginCache(this.file);
  final File? file;
  final Map<String, (PluginFormat, int, int, List<CachedPlugin>)> _files = {};

  static const maxBytes = 2 * 1024 * 1024;
  static const maxFiles = 2000;
  static const maxPlugins = 128;

  /// Reads the file in place of what is held; without a file (in memory only) what is held stays.
  Future<void> load() async {
    final f = file;
    if (f == null) return;
    _files.clear();
    try {
      if (!await f.exists() || await f.length() > maxBytes) return;
      loadText(await f.readAsString());
    } on FileSystemException {
      // Unreadable: empty.
    }
  }

  /// Reads [text] (the file's contents) in place of what is held; garbage reads as empty.
  void loadText(String text) {
    _files.clear();
    Object? j;
    try {
      j = jsonDecode(text);
    } on FormatException {
      return;
    }
    if (j is! Map || j['v'] != 1 || j['files'] is! Map) return;
    for (final e in (j['files'] as Map).entries.take(maxFiles)) {
      final path = e.key, v = e.value;
      if (path is! String || path.isEmpty || path.length > 4096 || v is! Map) continue;
      final format = PluginFormat.values.where((f) => f.name == v['format']).firstOrNull;
      final size = v['size'], modified = v['modified'], plugins = v['plugins'];
      if (format == null || size is! int || modified is! int || plugins is! List) continue;
      _files[path] = (format, size, modified, [
        for (final p in plugins.take(maxPlugins))
          if (p is Map && p['id'] is String && (p['id'] as String).isNotEmpty && (p['id'] as String).length <= 256)
            CachedPlugin(id: p['id'] as String, name: cleanPluginText(p['name']), vendor: cleanPluginText(p['vendor']),
                role: cleanPluginText(p['role'], max: 32), instrument: p['instrument'] == true),
      ]);
    }
  }

  String toText() => jsonEncode({
        'v': 1,
        'files': {
          for (final e in _files.entries)
            e.key: {
              'format': e.value.$1.name,
              'size': e.value.$2,
              'modified': e.value.$3,
              'plugins': [for (final p in e.value.$4) p.toJson()],
            },
        },
      });

  Future<void> save() async {
    final f = file;
    if (f == null) return;
    await f.parent.create(recursive: true);
    await writeFileAtomically(f, toText(), flush: false);
  }

  /// What [file] held, while it is the same file (size and time unchanged); null when unknown or stale.
  List<CachedPlugin>? pluginsOf(PluginFile file) {
    final e = _files[file.path];
    return e == null || e.$2 != file.size || e.$3 != file.modified ? null : e.$4;
  }

  /// Remembers what [file] held (at most [maxPlugins]).
  void remember(PluginFile file, List<CachedPlugin> plugins) {
    _files.remove(file.path);
    while (_files.length >= maxFiles) {
      _files.remove(_files.keys.first);
    }
    _files[file.path] = (file.format, file.size, file.modified, plugins.take(maxPlugins).toList());
  }

  /// The file that last held plug-in [componentId] (its path and format), or null: a project names plug-ins by id,
  /// and this finds the file to load again on this device.
  (String, PluginFormat)? fileOf(String componentId) {
    for (final e in _files.entries) {
      if (e.value.$4.any((p) => p.id == componentId)) return (e.key, e.value.$1);
    }
    return null;
  }

  /// The remembered plug-in [componentId], or null.
  CachedPlugin? plugin(String componentId) {
    for (final e in _files.values) {
      for (final p in e.$4) {
        if (p.id == componentId) return p;
      }
    }
    return null;
  }
}
