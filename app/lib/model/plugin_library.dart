// Third-party CLAP and VST3 plug-ins in the app: the browser's rows, the per-file trust choice, loading, and the idle pump.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../engine/engine.dart';
import 'app_state.dart';
import 'arrange_fx.dart';
import 'files_catalog.dart';
import 'native_trust.dart';
import 'plugin_discovery.dart';
import 'project_dependencies.dart' show projectComponentUsers;

/// One row of the effect browser for a plug-in: a plug-in the file held when it was last loaded ([componentId] set),
/// or, for a file never loaded (or changed since), the file itself.
class PluginEntry {
  const PluginEntry({required this.name, required this.file, this.componentId, this.instrument});
  final String name;
  final PluginFile file;
  final String? componentId;

  /// Whether it plays notes; null while unknown (a file not loaded yet).
  final bool? instrument;

  /// Unique among the rows, and its favourites key.
  String get key => componentId == null ? 'pluginfile:${file.path}' : 'plugin:$componentId';

  String get formatLabel => file.format == PluginFormat.clap ? 'CLAP' : 'VST3';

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
    {required PluginFormat format, required NativeComponentTrust trust});
typedef PluginScan = Future<ComponentScan> Function(String path, {required PluginFormat format});

/// This device's plug-ins: the files found ([refresh]), what each held ([cache]), the user's Isolated, Trusted or
/// Blocked per file ([trust], keyed by its path and the SHA-256 of the engine's static scan, so a changed file asks
/// again), what is loaded this session, and the idle pump that runs only while something is loaded.
class PluginLibrary {
  PluginLibrary({this.load, this.scan, this.idle, required this.cache, this.trust, this.roots});

  final PluginLoad? load;
  final PluginScan? scan;
  final Future<int> Function()? idle;
  final PluginCache cache;
  final NativeTrustStore? trust;

  /// Where to look: (CLAP folders, VST3 folders); null: [pluginSearchFolders] for this platform.
  final Future<(List<String>, List<String>)> Function()? roots;

  /// The plug-in files found by the last [refresh].
  List<PluginFile> files = const [];

  final Map<String, (NativeComponentTrust, List<CachedPlugin>)> _loadedFiles = {};

  /// Component id -> the trust its file was loaded under, for every plug-in loaded this session.
  final Map<String, NativeComponentTrust> loaded = {};

  /// A project's plug-ins that aren't playing, and why (with the reason for a failure).
  final Map<String, (PluginProblem, String)> problems = {};

  /// How often the idle pump runs while plug-ins are loaded (the engine asks for 50-100 ms; the slow end saves power).
  static const idleEvery = Duration(milliseconds: 100);
  Timer? _idleTimer;
  bool _idling = false;
  Future<void>? _stores;

  /// Reads the cache and the trust store once.
  Future<void> ready() => _stores ??= () async {
        await cache.load();
        await trust?.load();
      }();

  /// Lists the plug-in folders again (nothing is opened but folders and moduleinfo.json).
  Future<void> refresh() async {
    await ready();
    final r = roots;
    if (r == null) return;
    final (clap, vst3) = await r();
    files = await discoverPluginFiles(clapRoots: clap, vst3Roots: vst3);
  }

  bool isLoaded(String path) => _loadedFiles.containsKey(path);

  /// The plug-ins a file loaded this session held.
  List<CachedPlugin> loadedFrom(String path) => _loadedFiles[path]?.$2 ?? const [];

  /// The browser's rows: each remembered plug-in of a file that is unchanged, else the file itself.
  List<PluginEntry> get entries => [
        for (final f in files)
          if (cache.pluginsOf(f) case final plugins? when plugins.isNotEmpty)
            for (final p in plugins)
              PluginEntry(name: p.name.isEmpty ? p.id : p.name, file: f, componentId: p.id, instrument: p.instrument)
          else
            PluginEntry(name: f.displayName, file: f, instrument: f.instrumentHint),
      ];

  static String _trustId(String path) => 'plugin:$path';

  /// The remembered choice for this exact file (its scan's [sha256]), or null: ask.
  NativeComponentTrust? decide(String path, String sha256) => trust?.decide(_trustId(path), sha256);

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

  /// Loads [file] under [choice] (never Blocked): what it held is remembered, and the idle pump starts. An Isolated
  /// choice that fails is dropped (scan [sha256]), so the next try asks again, as for C++ components.
  Future<PluginLoadResult> loadFile(PluginFile file, NativeComponentTrust choice, {String sha256 = ''}) async {
    final l = load;
    if (choice == NativeComponentTrust.blocked) throw ArgumentError('a Blocked plug-in is not loaded');
    if (l == null) return const PluginLoadResult(ok: false, error: 'Plug-ins load when the audio engine runs.');
    await ready();  // the cache read first, so what this load remembers is kept
    final r = await l(file.path, format: file.format, trust: choice);
    if (!r.ok || r.plugins.isEmpty) {
      if (choice == NativeComponentTrust.isolated && sha256.isNotEmpty && trust != null) {
        trust!.withdraw(_trustId(file.path), sha256);
        await trust!.save();
      }
      return r.ok ? PluginLoadResult(ok: false, error: r.skipped.isEmpty ? 'it holds no plug-in C.A.W can play'
          : r.skipped.join('; ')) : r;
    }
    final plugins = [
      for (final p in r.plugins)
        if (p.id.isNotEmpty)
          CachedPlugin(id: p.id, name: cleanPluginText(p.name), role: cleanPluginText(p.role, max: 32),
              instrument: p.role == 'instrument'),
    ];
    _loadedFiles[file.path] = (choice, plugins);
    for (final p in plugins) {
      loaded[p.id] = choice;
      problems.remove(p.id);
    }
    cache.remember(file, plugins);
    unawaited(cache.save().catchError((_) {}));
    _startIdle();
    return r;
  }

  void _startIdle() {
    final pump = idle;
    if (pump == null || _idleTimer != null || loaded.isEmpty) return;
    _idleTimer = Timer.periodic(idleEvery, (_) {
      if (_idling) return;  // the last one is still running: skip, never pile up
      _idling = true;
      pump().catchError((Object _) {
        dispose();  // the engine is gone
        return -1;
      }).whenComplete(() => _idling = false);
    });
  }

  bool get idleRunning => _idleTimer != null;

  void dispose() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }
}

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
    return _libraries[this] = _deviceLibrary(this);
  }

  /// Tests set a library of their own.
  set plugins(PluginLibrary library) => _libraries[this] = library;

  /// The audio period now: the running stream's, else the size chosen in Settings (0: not known).
  int get audioPeriodFrames {
    final st = audioStatus;
    return st != null && st.running && st.periodFrames > 0 ? st.periodFrames : settings.bufferFrames;
  }

  /// Loads [file] under [choice] and makes its plug-ins known to the browser, the device cards and playback.
  Future<PluginLoadResult> loadPluginFile(PluginFile file, NativeComponentTrust choice, {String sha256 = ''}) async {
    final r = await plugins.loadFile(file, choice, sha256: sha256);
    if (r.ok) await _afterPluginLoad();
    return r;
  }

  Future<void> _afterPluginLoad() async {
    final list = await refreshNativeCatalog();
    componentCatalog.set(list);
    notifyListeners();
    resyncEngine();
  }

  /// The plug-ins the open project names, loaded again under the choices remembered for their files; one without a
  /// choice waits in [PluginLibrary.problems] (its card offers the trust sheet), one Blocked or missing says so.
  Future<void> loadProjectPlugins() async {
    if (engine == null) return;
    final lib = plugins;
    await lib.ready();
    final opened = project;
    var any = false;
    for (final id in projectComponentUsers(opened).keys) {
      if (isBuiltinComponent(id) || cppComponentFor(id) != null || lib.loaded.containsKey(id)) continue;
      final where = lib.cache.fileOf(id);
      if (where == null) continue;  // not a plug-in this device knows: the card says it is missing
      if (lib.isLoaded(where.$1)) continue;  // loaded, but without this id (the file changed)
      final file = await pluginFileAt(where.$1, where.$2);
      if (file == null) {
        lib.problems[id] = (PluginProblem.failed, 'its file is gone: ${where.$1}');
        continue;
      }
      final scan = await lib.scanFile(file);
      if (!identical(project, opened)) return;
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
      if (!identical(project, opened)) return;
      if (r.ok) {
        any = true;
      } else {
        lib.problems[id] = (PluginProblem.failed, r.error);
      }
    }
    if (any) {
      await _afterPluginLoad();
    } else {
      notifyListeners();
    }
  }

  /// Stops the idle pump (the app closes).
  void disposePlugins() => _libraries[this]?.dispose();
}

PluginLibrary _deviceLibrary(AppState state) {
  final e = state.engine;
  if (e == null) return PluginLibrary(cache: PluginCache(null));
  // The stores are app-private files, read on first use.
  final dir = getApplicationSupportDirectory();
  final cache = _LazyCache(dir);
  return PluginLibrary(
    load: e.loadPlugin,
    scan: e.scanPlugin,
    idle: e.pluginIdle,
    cache: cache,
    trust: _LazyTrust(dir),
    roots: () async {
      final plugins = '${(await dir).path}${Platform.pathSeparator}plugins';
      final os = Platform.operatingSystem;
      return pluginSearchFolders(os: os, env: Platform.environment, appPlugins: plugins);
    },
  );
}

// The cache and trust store in the app's support folder, which is known only after a platform call.
class _LazyCache extends PluginCache {
  _LazyCache(this._dir) : super(null);
  final Future<Directory> _dir;
  File? _file;

  @override
  File? get file => _file;

  @override
  Future<void> load() async {
    _file = File('${(await _dir).path}${Platform.pathSeparator}plugin-cache.json');
    await super.load();
  }
}

class _LazyTrust extends NativeTrustStore {
  _LazyTrust(this._dir) : super(File(''));
  final Future<Directory> _dir;
  File? _file;

  @override
  File get file => _file ?? super.file;

  @override
  Future<void> load() async {
    _file = File('${(await _dir).path}${Platform.pathSeparator}plugin-trust.json');
    await super.load();
  }
}

/// The browser's rows that fit a picker: [instruments] lists those that play notes, [effects] the others; a file
/// whose contents aren't known yet fits either.
List<PluginEntry> pluginRows(List<PluginEntry> all, {required bool instruments, required bool effects}) => [
      for (final p in all)
        if (p.instrument == null || (p.instrument! ? instruments : effects)) p,
    ];

