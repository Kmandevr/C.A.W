// Third-party CLAP and VST3 plug-ins in the app: the browser's rows, the per-file trust choice, loading, and the idle pump.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:caw_services/sha256.dart';
import 'package:path_provider/path_provider.dart';

import '../engine/engine.dart';
import 'app_state.dart';
import 'arrange_fx.dart';
import 'files_catalog.dart';
import 'native_trust.dart';
import 'plugin_discovery.dart';
import 'project.dart';
import 'project_dependencies.dart' show projectComponentUsers;

/// The favourites key of plug-in file [path] before it has been loaded: a hash of the path, so a long path stays
/// within the favourites' key limit (400 characters).
String pluginFileKey(String path) => 'pluginfile:${sha256Hex(utf8.encode(path)).substring(0, 40)}';

/// The favourites key of loaded plug-in [componentId] (at most 256 characters, [PluginCache]).
String pluginKey(String componentId) => 'plugin:$componentId';

/// One row of the effect browser for a plug-in: a plug-in the file held when it was last loaded ([componentId] set),
/// or, for a file never loaded (or changed since), the file itself.
class PluginEntry {
  const PluginEntry({required this.name, required this.file, this.componentId, this.instrument, this.vendor = ''});
  final String name;

  /// Who made it, from the last load or, before one, a VST3 file's moduleinfo.json ('' while unknown).
  final String vendor;
  final PluginFile file;
  final String? componentId;

  /// Whether it plays notes; null while unknown (a file not loaded yet).
  final bool? instrument;

  /// Unique among the rows, and its favourites key.
  String get key => componentId == null ? pluginFileKey(file.path) : pluginKey(componentId!);

  String get formatLabel => switch (file.format) {
        PluginFormat.clap => 'CLAP',
        PluginFormat.vst3 => 'VST3',
        PluginFormat.lv2 => 'LV2',
      };

  /// The one-line description under the name, as a built-in's.
  String get description => componentId == null
      ? '$formatLabel plug-in'
      : '$formatLabel ${instrument == true ? 'instrument' : 'effect'}';

  /// A VST3 class's sub categories (from moduleinfo.json) when the file has one class; empty otherwise.
  List<String> get categories => file.classes.length == 1 ? file.classes.first.subCategories : const [];
}

/// Why a plug-in a project names isn't playing.
enum PluginProblem { needsTrust, blocked, failed }

/// The engine's plug-in calls; functions, so tests can stand in for them.
typedef PluginLoad = Future<PluginLoadResult> Function(String path,
    {required PluginFormat format, required NativeComponentTrust trust, String? sha256});
typedef PluginScan = Future<ComponentScan> Function(String path, {required PluginFormat format});

/// This device's plug-ins: the files found ([refresh]), what each held ([cache]), the user's Isolated, Trusted or
/// Blocked per file ([trust], keyed by its path and the SHA-256 of the engine's static scan, so a changed file asks
/// again), what is loaded this session, and the idle pump.
class PluginLibrary {
  PluginLibrary({this.load, this.scan, this.idle, this.unload, this.withhold, required this.cache, this.trust, this.roots}) {
    // A file the user withdraws (Blocked, or Isolated after Trusted, or forgotten) stops being lent to renders at
    // once, even to one already submitted but not started (API 60), and leaves [exportable] until it loads again.
    trust?.onRevoked = _revoked;
  }

  final PluginLoad? load;
  final PluginScan? scan;
  final Future<int> Function()? idle;
  final Future<void> Function(String path)? unload;
  /// Engine.withholdNativeComponent: stops the live engine lending a plug-in to renders; null in tests without one.
  final Future<bool> Function(String id)? withhold;
  final PluginCache cache;
  final NativeTrustStore? trust;

  /// Where to look, per format; null: nowhere (tests set [files]).
  final Future<PluginRoots> Function()? roots;

  /// The plug-in files found by the last [refresh].
  List<PluginFile> files = const [];

  final Map<String, (NativeComponentTrust, List<CachedPlugin>)> _loadedFiles = {};
  final Map<String, String> _loadedSha = {};  // path -> the SHA-256 its choice was made for ('' when not known)
  final Set<String> _withheld = {};            // paths withdrawn since they loaded: never lent until loaded again
  final Map<String, Future<PluginLoadResult>> _loading = {};

  /// Component id -> the trust its file was loaded under, for every plug-in loaded this session.
  final Map<String, NativeComponentTrust> loaded = {};

  /// The open project's plug-ins that aren't playing, and why (with the reason for a failure).
  final Map<String, (PluginProblem, String)> problems = {};

  /// [PluginLoadResult.errorCode] of a load refused because the file's bytes are no longer the ones the user's choice
  /// was made on (the scan's SHA-256): the choice stays, and the user is asked again for the file as it is now.
  static const fileChangedCode = -2;
  static const fileChanged = 'the file changed since it was chosen; choose again';

  /// How often the idle pump runs while it is wanted (the engine asks for 50-100 ms; the slow end saves power).
  static const idleEvery = Duration(milliseconds: 100);

  /// Whether the pump is wanted besides something being loaded (the app: in the foreground and the open project
  /// uses a loaded plug-in); null: whenever something is loaded.
  bool Function()? idleWanted;
  Timer? _idleTimer;
  bool _idling = false;
  bool _disposed = false;
  bool get disposed => _disposed;
  Future<void>? _stores;

  /// Reads the cache and the trust store once.
  Future<void> ready() => _stores ??= () async {
        await cache.load();
        await trust?.load();
      }();

  /// How long a listing is used before an open of the browser lists the folders again.
  static const listingFresh = Duration(minutes: 1);
  DateTime? _listed;
  Future<void>? _listing;

  /// Lists the plug-in folders again, on a helper isolate (nothing is opened but folders and moduleinfo.json), unless
  /// a listing is running or one finished less than [listingFresh] ago ([force]: list anyway once none is running).
  Future<void> refresh({bool force = false}) {
    final running = _listing;
    if (running != null) return running;
    final at = _listed;
    if (!force && at != null && DateTime.now().difference(at) < listingFresh) return ready();
    return _listing = () async {
      try {
        await ready();
        final r = roots;
        if (r == null || _disposed) return;
        final found = await _discoverOffThread(await r(), Platform.isWindows);
        if (!_disposed) files = found;
      } finally {
        _listed = DateTime.now();
        _listing = null;
      }
    }();
  }

  bool isLoaded(String path) => _loadedFiles.containsKey(path);

  /// The loaded plug-ins an export may borrow from the live engine (API 60's part of the allow-list): those of each
  /// file loaded this session whose remembered choice for the bytes it loaded is still the trust it loaded under
  /// (Trusted or Isolated; never one Blocked, changed or forgotten since, which [withhold] withdrew in the engine).
  /// The engine lends of these only what a render's project names.
  Set<String> get exportable => {
        for (final MapEntry(key: path, value: (choice, plugins)) in _loadedFiles.entries)
          if (!_withheld.contains(path) && _stillChosen(path, choice))
            for (final p in plugins) p.id,
      };

  bool _stillChosen(String path, NativeComponentTrust choice) {
    if (choice == NativeComponentTrust.blocked) return false;
    final t = trust;
    if (t == null) return true;  // no store (tests): nothing can change the choice it loaded under
    final sha = _loadedSha[path] ?? '';
    return sha.isNotEmpty && t.decide(_trustId(path), sha) == choice;
  }

  // The trust store heard a withdrawn choice for a plug-in file ('plugin:<path>'): the engine stops lending its
  // plug-ins.
  void _revoked(String trustId) {
    if (!trustId.startsWith('plugin:')) return;
    final path = trustId.substring('plugin:'.length);
    final had = _loadedFiles[path];
    if (had == null) return;
    _withheld.add(path);
    for (final p in had.$2) {
      unawaited(withhold?.call(p.id).catchError((Object _) => false));
    }
  }

  /// The plug-ins a file loaded this session held.
  List<CachedPlugin> loadedFrom(String path) => _loadedFiles[path]?.$2 ?? const [];

  /// The browser's rows: each remembered plug-in of a file that is unchanged, else the file itself.
  List<PluginEntry> get entries => [
        for (final f in files)
          if (cache.pluginsOf(f) case final plugins? when plugins.isNotEmpty)
            for (final p in plugins)
              PluginEntry(name: p.name.isEmpty ? p.id : p.name, file: f, componentId: p.id, instrument: p.instrument,
                  vendor: p.vendor)
          else
            PluginEntry(name: f.displayName, file: f, instrument: f.instrumentHint, vendor: f.vendorHint),
      ];

  static String _trustId(String path) => 'plugin:$path';

  /// The remembered choice for this exact file (its scan's [sha256]), or null: ask.
  NativeComponentTrust? decide(String path, String sha256) => trust?.decide(_trustId(path), sha256);

  /// Remembers [choice] for this exact file (replacing an earlier one for the same bytes) and saves it.
  Future<void> remember(String path, String sha256, NativeComponentTrust choice) async {
    final t = trust;
    if (t == null) return;
    await ready();
    t.remember(_trustId(path), sha256, choice);
    await t.save();
  }

  /// The static scan of [file] for the trust sheet and the trust key (nothing of it runs).
  Future<ComponentScan> scanFile(PluginFile file) {
    final s = scan;
    if (s == null) return Future.value(const ComponentScan(ok: false, error: 'Plug-ins load when the audio engine runs.'));
    return s(file.path, format: file.format);
  }

  /// Loads [file] under [choice] (never Blocked) for the exact bytes the choice was made on ([sha256], the scan's;
  /// the engine refuses a file that hashes otherwise, [fileChangedCode]). What it held is remembered. One load per
  /// path at a time: a second call while one runs gets the same result, and a file already loaded answers at once.
  /// An Isolated choice the engine can't run is dropped, so the next try asks again, as for C++ components; a changed
  /// file or one the engine already has never drops a choice.
  Future<PluginLoadResult> loadFile(PluginFile file, NativeComponentTrust choice, {String sha256 = ''}) {
    if (choice == NativeComponentTrust.blocked) throw ArgumentError('a Blocked plug-in is not loaded');
    if (_loadedFiles[file.path] case final had?) return Future.value(_answer(had.$2));
    return _loading[file.path] ??= _loadOnce(file, choice, sha256).whenComplete(() {
      _loading.remove(file.path);  // a block: returning the removed future would wait on itself
    });
  }

  static PluginLoadResult _answer(List<CachedPlugin> plugins) => PluginLoadResult(ok: true, plugins: [
        for (final p in plugins) LoadedPlugin(id: p.id, name: p.name, vendor: p.vendor, role: p.role, format: ''),
      ]);

  Future<PluginLoadResult> _loadOnce(PluginFile file, NativeComponentTrust choice, String sha256) async {
    final l = load;
    if (l == null) return const PluginLoadResult(ok: false, error: 'Plug-ins load when the audio engine runs.');
    await ready();  // the cache read first, so what this load remembers is kept
    if (_disposed) return const PluginLoadResult(ok: false, error: 'C.A.W is closing.');
    final r = await l(file.path, format: file.format, trust: choice, sha256: sha256.isEmpty ? null : sha256);
    if (r.errorCode == cawPluginErrorAlreadyLoaded) {
      // The engine has it already (loaded before this library knew): what the cache remembers of it stands.
      final known = cache.pluginsOf(file);
      if (known == null || known.isEmpty) return r;
      _register(file, choice, known, sha256);
      return _answer(known);
    }
    final changed = (!r.ok && r.error.contains('SHA-256 differs')) ||
        (r.ok && sha256.isNotEmpty && r.sha256.toLowerCase() != sha256.toLowerCase());
    if (changed) {
      if (r.ok) await unload?.call(file.path);  // never kept for bytes nobody chose
      return const PluginLoadResult(ok: false, error: fileChanged, errorCode: fileChangedCode);
    }
    if (!r.ok || r.plugins.isEmpty) {
      if (choice == NativeComponentTrust.isolated && sha256.isNotEmpty && trust != null && !_disposed) {
        trust!.withdraw(_trustId(file.path), sha256);
        await trust!.save();
      }
      return r.ok ? PluginLoadResult(ok: false, error: r.skipped.isEmpty ? 'it holds no plug-in C.A.W can play'
          : r.skipped.join('; ')) : r;
    }
    final plugins = [
      for (final p in r.plugins)
        if (p.id.isNotEmpty)
          CachedPlugin(id: p.id, name: cleanPluginText(p.name), vendor: cleanPluginText(p.vendor),
              role: cleanPluginText(p.role, max: 32),
              instrument: p.role == 'instrument'),
    ];
    _register(file, choice, plugins, sha256.isNotEmpty ? sha256 : r.sha256);
    cache.remember(file, plugins);
    unawaited(cache.save().catchError((_) {}));
    return r;
  }

  void _register(PluginFile file, NativeComponentTrust choice, List<CachedPlugin> plugins, String sha256) {
    _loadedFiles[file.path] = (choice, plugins);
    _loadedSha[file.path] = sha256;  // the key the choice was remembered under (the scan's, as given)
    _withheld.remove(file.path);
    for (final p in plugins) {
      loaded[p.id] = choice;
      problems.remove(p.id);
    }
    updateIdle();
  }

  /// Starts or stops the idle pump: it runs only while something is loaded and [idleWanted] says so.
  void updateIdle() {
    final pump = idle;
    final want = !_disposed && pump != null && loaded.isNotEmpty && (idleWanted?.call() ?? true);
    if (!want) {
      _idleTimer?.cancel();
      _idleTimer = null;
      return;
    }
    _idleTimer ??= Timer.periodic(idleEvery, (_) {
      if (_idling || _disposed) return;  // the last one is still running: skip, never pile up
      _idling = true;
      pump().catchError((Object _) {
        dispose();  // the engine is gone
        return -1;
      }).whenComplete(() => _idling = false);
    });
  }

  bool get idleRunning => _idleTimer != null;

  void dispose() {
    _disposed = true;
    _idleTimer?.cancel();
    _idleTimer = null;
  }
}

// The folder walk on a helper isolate (a top-level function, so nothing of the library is sent with it).
Future<List<PluginFile>> _discoverOffThread(PluginRoots roots, bool windows) => Isolate.run(() =>
    discoverPluginFiles(clapRoots: roots.clap, vst3Roots: roots.vst3, lv2Roots: roots.lv2, windows: windows));

/// CAW_PLUGIN_ERROR_ALREADY_LOADED (caw.h): the engine has this file loaded already.
const cawPluginErrorAlreadyLoaded = 16;

/// Whether an Isolated plug-in or component plays dry at [periodFrames]: the engine renders a device period over
/// 512 frames in 512-frame calls back to back, and an isolated instance's blocks miss from the second call on
/// (docs/engine.md, Isolated loading).
bool isolatedPlaysDry(int periodFrames) => periodFrames > 512;

final _libraries = Expando<PluginLibrary>('plug-in library');

extension PluginsOnState on AppState {
  /// This device's plug-ins (made on first use; without an engine it lists and loads nothing, and is made again once
  /// there is one).
  PluginLibrary get plugins {
    final made = _libraries[this];
    if (made != null && (made.load != null || engine == null)) return made;
    return plugins = _deviceLibrary(this);
  }

  /// Tests set a library of their own. The idle pump follows this state: it runs while the app is in the foreground
  /// and the open project uses a loaded plug-in.
  set plugins(PluginLibrary library) {
    _libraries[this] = library;
    library.idleWanted = () => foreground.value && _projectUsesLoadedPlugin(library);
    addListener(library.updateIdle);
    foreground.addListener(library.updateIdle);
    library.updateIdle();
  }

  bool _projectUsesLoadedPlugin(PluginLibrary lib) {
    if (lib.loaded.isEmpty) return false;
    final p = project;
    bool any(Iterable<ComponentUseDoc> uses) => uses.any((u) => lib.loaded.containsKey(u.id));
    if (any(p.masterComponents)) return true;
    for (final l in p.layers) {
      if (any(l.components) || any(l.noteComponents) || (l.instrument != null && lib.loaded.containsKey(l.instrument!.id))) {
        return true;
      }
    }
    return false;
  }

  /// The audio period now: the running stream's, else the size chosen in Settings (0: not known).
  int get audioPeriodFrames {
    final st = audioStatus;
    return st != null && st.running && st.periodFrames > 0 ? st.periodFrames : settings.bufferFrames;
  }

  /// Loads [file] under [choice] (for its scan's [sha256]) and makes its plug-ins known to the browser, the device
  /// cards and playback.
  Future<PluginLoadResult> loadPluginFile(PluginFile file, NativeComponentTrust choice, {String sha256 = ''}) async {
    final lib = plugins;
    final r = await lib.loadFile(file, choice, sha256: sha256);
    if (r.ok && !lib.disposed) {
      _favouritesFollow(file, lib.loadedFrom(file.path));
      await _afterPluginLoad(lib);
    }
    return r;
  }

  // A star given to a file before it was loaded moves to the plug-ins it holds.
  void _favouritesFollow(PluginFile file, List<CachedPlugin> held) {
    final f = filesFavourites;
    if (!f.keys.remove(pluginFileKey(file.path))) return;
    for (final p in held) {
      f.keys.add(pluginKey(p.id));
    }
    unawaited(f.save().catchError((_) {}));
  }

  Future<void> _afterPluginLoad(PluginLibrary lib) async {
    final list = await refreshNativeCatalog();
    if (lib.disposed) return;
    componentCatalog.set(list);
    notifyListeners();
    resyncEngine();
  }

  /// The plug-ins the open project names, loaded again under the choices remembered for their files; one without a
  /// choice waits in [PluginLibrary.problems] (its card offers the trust sheet), one Blocked or missing says so.
  Future<void> loadProjectPlugins() async {
    final lib = plugins;
    if (lib.load == null) return;  // no engine: nothing loads
    lib.problems.clear();  // the open project's only
    final opened = project;
    // Only a component that is neither built in, the project's C++ nor loaded can be a plug-in to load: a project
    // without one reads no store (and opens no folder).
    final candidates = [
      for (final id in projectComponentUsers(opened).keys)
        if (!isBuiltinComponent(id) && cppComponentFor(id) == null && !lib.loaded.containsKey(id)) id,
    ];
    if (candidates.isEmpty) return;
    await lib.ready();
    if (lib.disposed) return;
    var any = false;
    for (final id in candidates) {
      if (!identical(project, opened) || lib.disposed) break;
      if (lib.loaded.containsKey(id)) continue;
      final where = lib.cache.fileOf(id);
      if (where == null) continue;  // not a plug-in this device knows: the card says it is missing
      if (lib.isLoaded(where.$1)) {
        lib.problems[id] = (PluginProblem.failed, 'its file no longer holds it');
        continue;
      }
      final file = await pluginFileAt(where.$1, where.$2);
      if (file == null) {
        lib.problems[id] = (PluginProblem.failed, 'its file is gone: ${where.$1}');
        continue;
      }
      final scan = await lib.scanFile(file);
      if (!identical(project, opened) || lib.disposed) break;
      if (!scan.ok || scan.sha256.isEmpty) {
        lib.problems[id] = (PluginProblem.failed, scan.error.isEmpty ? 'its file could not be read' : scan.error);
        continue;
      }
      final choice = lib.decide(file.path, scan.sha256);
      if (choice == null) {
        lib.problems[id] = (PluginProblem.needsTrust, '');
        continue;
      }
      if (choice == NativeComponentTrust.blocked) {
        lib.problems[id] = (PluginProblem.blocked, '');
        continue;
      }
      final r = await lib.loadFile(file, choice, sha256: scan.sha256);
      if (r.ok) {
        any = true;
        _favouritesFollow(file, lib.loadedFrom(file.path));
        if (!lib.loaded.containsKey(id)) lib.problems[id] = (PluginProblem.failed, 'its file no longer holds it');
      } else {
        lib.problems[id] = r.errorCode == PluginLibrary.fileChangedCode
            ? (PluginProblem.needsTrust, PluginLibrary.fileChanged)
            : (PluginProblem.failed, r.error);
      }
    }
    if (lib.disposed) return;
    if (any) {
      await _afterPluginLoad(lib);  // whatever loaded plays, even when another project opened meanwhile
    } else {
      notifyListeners();
    }
  }

  /// The loaded plug-ins an export may borrow ([PluginLibrary.exportable]); none before a library is made.
  Set<String> get exportablePlugins => _libraries[this]?.exportable ?? const {};

  /// Stops the idle pump (the app closes).
  void disposePlugins() => _libraries[this]?.dispose();
}

PluginLibrary _deviceLibrary(AppState state) {
  final e = state.engine;
  if (e == null) return PluginLibrary(cache: PluginCache(null));
  // The stores are app-private files, read on first use; the folder is asked for then too (a platform call that
  // fails where there is no platform, as in tests: the stores then stay empty).
  Future<Directory>? support;
  Future<Directory> dir() => support ??= getApplicationSupportDirectory();
  final cache = _LazyCache(dir);
  return PluginLibrary(
    load: e.loadPlugin,
    scan: e.scanPlugin,
    idle: e.pluginIdle,
    unload: (path) => e.unloadPlugin(path).then((_) {}, onError: (Object _) {}),
    withhold: e.withholdNativeComponent,
    cache: cache,
    trust: _LazyTrust(dir),
    roots: () async {
      String? plugins;  // the app's own folder, when the platform has one
      try {
        plugins = '${(await dir()).path}${Platform.pathSeparator}plugins';
      } catch (_) {}
      return pluginSearchFolders(os: Platform.operatingSystem, env: Platform.environment, appPlugins: plugins);
    },
  );
}

// The cache and trust store in the app's support folder, which is known only after a platform call.
class _LazyCache extends PluginCache {
  _LazyCache(this._dir) : super(null);
  final Future<Directory> Function() _dir;
  File? _file;

  @override
  File? get file => _file;

  @override
  Future<void> load() async {
    try {
      _file = File('${(await _dir()).path}${Platform.pathSeparator}plugin-cache.json');
    } catch (_) {
      return;  // no support folder: nothing remembered
    }
    await super.load();
  }
}

class _LazyTrust extends NativeTrustStore {
  _LazyTrust(this._dir) : super(File(''));
  final Future<Directory> Function() _dir;
  File? _file;

  @override
  File get file => _file ?? super.file;

  @override
  Future<void> load() async {
    try {
      _file = File('${(await _dir()).path}${Platform.pathSeparator}plugin-trust.json');
    } catch (_) {
      return;  // no support folder: no choice remembered, so every plug-in asks
    }
    await super.load();
  }
}

/// The browser's rows that fit a picker: [instruments] lists those that play notes, [effects] the others; a file
/// whose contents aren't known yet fits either.
List<PluginEntry> pluginRows(List<PluginEntry> all, {required bool instruments, required bool effects}) => [
      for (final p in all)
        if (p.instrument == null || (p.instrument! ? instruments : effects)) p,
    ];

