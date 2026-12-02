/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-FileContributor: Sebastian Thomschke, Vegard IT GmbH
 * SPDX-License-Identifier: Apache-2.0
 */
import 'dart:async';
import 'dart:collection';
import 'dart:io' as io;

import 'package:hotreloader/src/package.dart';
import 'package:hotreloader/src/util/docker.dart' as docker;
import 'package:hotreloader/src/util/iterable.dart';
import 'package:hotreloader/src/util/vm.dart' as vm_utils;
import 'package:logging/logging.dart' as logging;
import 'package:path/path.dart' as p;
import 'package:stream_transform/stream_transform.dart' show RateLimit; // debounceBuffer
import 'package:vm_service/vm_service.dart' as vms;
import 'package:watcher/watcher.dart';

final log = new logging.Logger('hotreloader');

enum HotReloadResult {
  /**
   * Hot-reloading was not performed because of a veto by the onBeforeReload listener.
   */
  Skipped,

  /**
   * Hot-reloading of all isolate failed.
   */
  Failed,

  /**
   * Hot-reloading of some isolates failed.
   */
  PartiallySucceeded,

  /**
   * Hot-reloading of all isolates succeeded.
   */
  Succeeded
}

class BeforeReloadContext {
  /**
   * Is `null` on programmatic invocation of `HotReloader#reloadCode()`,
   * otherwise `non-null`
   */
  final WatchEvent? event;

  final vms.IsolateRef isolate;

  BeforeReloadContext(this.event, this.isolate);
}

class AfterReloadContext {
  final Iterable<WatchEvent>? events;
  final Map<vms.IsolateRef, vms.ReloadReport> reloadReports;
  final HotReloadResult result;

  /**
   * Time spent reloading the isolates, including the `onBeforeReload` checks.
   *
   * Excludes the debounce interval, waiting for earlier reloads, re-registering watchers after a package
   * config change and the `onAfterReload` callback.
   * A context created outside of [HotReloader] defaults to [Duration.zero].
   */
  final Duration duration;

  AfterReloadContext(this.events, this.reloadReports, this.result, {this.duration = Duration.zero});
}

/**
 * Hot code swap/reload service that uses https://pub.dev/packages/watcher to
 * monitor the file system for changes in *.dart files
 */
class HotReloader {
  static logging.Level get logLevel {
    return log.level;
  }

  static set logLevel(final logging.Level level) {
    log.level = level;
  }

  /**
   * Creates a new HotReloader instance that monitors and reloads Dart code changes.
   *
   * By default, watches `bin`, `lib`, and `test` directories for changes
   * and automatically triggers hot reload when Dart files are modified.
   *
   * Set [automaticReload] to `false` to require manual reload via [reloadCode].
   * An unexpected exception during an automatic reload is reported to the [Zone] that registered the watcher.
   * Exceptions during a programmatic reload complete the future returned by [reloadCode] with an error.
   *
   * The [debounceInterval] specifies the minimum time between reloads; changes within this window are batched together.
   *
   * When [watchDependencies] is `true`, changes to package dependencies also trigger reload. This includes the
   * whole directory of the package containing the launched script, including Dart files outside of `bin`, `lib`,
   * and `test`. With a package graph, the watcher also follows the launched package's direct development
   * dependencies outside the pub cache and their regular dependency trees.
   * When [watchDependencies] is `false`, only those three directories are monitored for Dart source changes.
   *
   * [excludedPaths] removes paths from the calculated watch list before
   * watchers are created.
   * Relative paths start at the project root (the workspace root in a pub workspace).
   * A watched parent directory still reports changes anywhere below it.
   *
   * - In a standalone package, use `{'./', 'test'}` to watch `bin` and `lib` while skipping `test`
   *   with [watchDependencies] enabled. This also drops coverage of nonstandard directories such as `routes`.
   * - In a workspace, use the actual path of the launched package. For a member at `apps/api`,
   *   the equivalent exclusions are `{'apps/api', 'apps/api/test'}`.
   * - Exclude a sibling dependency with its project-relative path, such as `../other-package`.
   *
   * The [onBeforeReload] callback can veto reloads by returning `false`.
   *
   * The [onAfterReload] callback receives reload results for custom handling.
   */
  static Future<HotReloader> create({
    final bool automaticReload = true,
    final Duration debounceInterval = const Duration(seconds: 1),
    final bool watchDependencies = true,
    final Set<String>? excludedPaths,
    final bool Function(BeforeReloadContext ctx)? onBeforeReload,
    final void Function(AfterReloadContext ctx)? onAfterReload,
  }) async {
    if (!new io.File('pubspec.yaml').existsSync()) {
      throw StateError('''
Error: [pubspec.yaml] file not found in current directory.
For hot code reloading to function properly, Dart needs to be run from the root of your project.''');
    }

    final instance = new HotReloader._(
      watchDependencies,
      excludedPaths,
      debounceInterval,
      await vm_utils.createVmService(),
      onBeforeReload,
      onAfterReload,
    );

    if (automaticReload) {
      await instance._registerWatchers();
    }
    return instance;
  }

  final bool Function(BeforeReloadContext ctx)? _onBeforeReload;
  final void Function(AfterReloadContext ctx)? _onAfterReload;

  final Duration _debounceInterval;
  final bool _watchDependencies;
  final Set<String>? _excludedPaths;
  bool _isStopping = false;
  Future<void> _pendingReload = Future<void>.value();
  final _watchedStreams = <StreamSubscription<List<WatchEvent>>>{};
  final vms.VmService _vmService;

  /**
   * private constructor
   */
  HotReloader._(
    this._watchDependencies,
    this._excludedPaths,
    this._debounceInterval,
    this._vmService,
    this._onBeforeReload,
    this._onAfterReload,
  );

  /**
   * registers all required file/directory watchers
   */
  Future<void> _registerWatchers() async {
    if (_watchedStreams.isNotEmpty) {
      await _stopWatching();
    }

    await Package.init();
    final packageUri = Package.packageUri;
    if (packageUri == null) {
      log.warning('Failed to watch: unable to define the package uri.');
      return;
    }

    // package:watcher 1.2.0 drops directory events when the input path ends with a separator.
    String toPath(final Uri uri) => p.normalize(uri.toFilePath());

    final packagePath = toPath(packageUri);
    final projectPath = toPath(Package.projectUri ?? packageUri);
    final excludedPaths = HashSet<String>(equals: p.equals, hashCode: p.hash);
    for (final entry in _excludedPaths ?? const <String>{}) {
      final path = entry.trim();
      // Join filesystem paths so names containing '#' or '%' keep their literal meaning.
      if (path.isNotEmpty) excludedPaths.add(p.normalize(p.join(projectPath, path)));
    }
    final watchList = ['bin', 'lib', 'test']
        .map((e) => p.join(packagePath, e))
        .whereIf(excludedPaths.isNotEmpty, (e) => !excludedPaths.contains(e))
        .toList();

    final configUri = Package.configUri;
    if (configUri != null) {
      watchList.add(configUri.toFilePath());
    }
    final graphPath = Package.graphUri?.toFilePath();
    if (graphPath != null) {
      watchList.add(graphPath);
    }

    if (_watchDependencies) {
      // The package's own directory has always been watched together with its dependencies, since
      // the package config lists it like any other package. Projects keeping sources outside of
      // bin/lib/test (e.g. the routes directory of Dart Frog) rely on that. It must be added
      // explicitly because a package is not part of its own dependency graph.
      final dependencyPaths = [packagePath];

      final dependencies = Package.dependencies;
      if (dependencies == null) {
        log.warning('Failed to watch package dependencies: not defined.');
      } else {
        dependencies.where((e) => !e.isPubCached).map((e) => toPath(e.uri)).forEach(dependencyPaths.add);
      }

      dependencyPaths.whereIf(excludedPaths.isNotEmpty, (e) => !excludedPaths.contains(e)).forEach(watchList.add);
    }

    watchList.sort();

    final isDockerized = await docker.isRunningInDockerContainer;
    log.fine('isDockerized: [$isDockerized]');

    final watchers = <Watcher>[];
    Stream<WatchEvent>? graphCreation;
    for (final path in watchList) {
      if (watchers.any((watcher) => _coversPath(watcher, path))) {
        log.fine('Skipped watching [$path] since parent path is already being watched');
        continue;
      }

      final fileType = io.FileSystemEntity.typeSync(path);
      if (path == graphPath && fileType == io.FileSystemEntityType.notFound) {
        // FileWatcher needs an existing file. Poll only the graph until its creation rebuilds the watch list.
        // Older SDKs may never create it, so use a fixed interval even when reload debouncing is disabled.
        final graph = io.File(path);
        graphCreation = Stream<bool>.periodic(const Duration(seconds: 1), (_) => graph.existsSync())
            .where((exists) => exists)
            .take(1)
            .map((_) => WatchEvent(ChangeType.ADD, path));
        log.config('Waiting for package graph [$path] to be created...');
        continue;
      }
      final Watcher watcher;
      if (fileType == io.FileSystemEntityType.file) {
        watcher = isDockerized ? PollingFileWatcher(path, pollingDelay: _debounceInterval) : FileWatcher(path);
      } else if (isDockerized || fileType == io.FileSystemEntityType.notFound) {
        watcher = PollingDirectoryWatcher(path, pollingDelay: _debounceInterval);
      } else {
        watcher = DirectoryWatcher(path);
      }
      log.config('Watching [$path] with [${watcher.runtimeType}]...');
      watchers.add(watcher);
    }

    for (final watcher in watchers) {
      // Older native watchers can also follow a linked child. Only its direct watcher should forward those events.
      final children = watchers.map((w) => w.path).where((path) => p.isWithin(watcher.path, path)).toList();
      final events = children.isEmpty
          ? watcher.events
          : watcher.events.where((event) => !children.any((child) => _containsPath(child, event.path)));
      final watchedStream = _subscribeToChanges(events);
      await watcher.ready;
      _watchedStreams.add(watchedStream);
    }
    if (graphCreation != null && !_isStopping) _watchedStreams.add(_subscribeToChanges(graphCreation));
  }

  StreamSubscription<List<WatchEvent>> _subscribeToChanges(final Stream<WatchEvent> events) =>
      events.debounceBuffer(_debounceInterval).listen(_onFilesModified);

  static bool _coversPath(final Watcher watcher, final String path) {
    final root = watcher.path;
    if (p.equals(root, path)) return true;
    if (!p.isWithin(root, path)) return false;
    if (watcher is PollingDirectoryWatcher) return true;

    // Modern native watchers do not descend through links. Check where the linked subtree actually lives.
    for (var entry = path; !p.equals(entry, root); entry = p.dirname(entry)) {
      if (!io.FileSystemEntity.isLinkSync(entry)) continue;
      try {
        final target = io.Link(entry).resolveSymbolicLinksSync();
        final realRoot = io.Directory(root).resolveSymbolicLinksSync();
        return _containsPath(realRoot, target);
      } on io.FileSystemException catch (error) {
        log.fine('Keeping a separate watch for [$path]: $error');
        return false;
      }
    }
    return true;
  }

  static bool _containsPath(final String root, final String path) => p.equals(root, path) || p.isWithin(root, path);

  /**
   * reloads the code of all isolates
   */
  Future<HotReloadResult> _reloadCode(
    final List<WatchEvent>? changes,
    final bool force,
  ) async {
    log.info('Hot-reloading code...');
    final stopwatch = Stopwatch()..start();

    final configPaths = {Package.configUri?.toFilePath(), Package.graphUri?.toFilePath()};
    final isConfigFileChanged =
        changes != null && changes.any((c) => configPaths.contains(io.File(c.path).absolute.path));

    final reloadReports = <vms.IsolateRef, vms.ReloadReport>{};
    final failedReloadReports = <vms.IsolateRef, vms.ReloadReport>{};
    for (final isolateRef in (await _vmService.getVM()).isolates ?? <vms.IsolateRef>[]) {
      if (isolateRef.id == null) {
        log.fine('Cannot hot-reload code of isolate [${isolateRef.name}] since its ID is null.');
        continue;
      }
      log.fine('Hot-reloading code of isolate [${isolateRef.name}]...');

      final onBeforeReload = _onBeforeReload;
      if (onBeforeReload != null) {
        if (changes == null) {
          final passed = onBeforeReload(BeforeReloadContext(null, isolateRef));
          if (!passed) {
            log.fine('Hot-reloading code of isolate [${isolateRef.name}] has been skipped because of listener veto.');
            continue;
          }
        } else {
          final passedChanges = changes
              .map((change) => BeforeReloadContext(change, isolateRef))
              .map(onBeforeReload)
              .where((passed) => passed)
              .length;
          if (passedChanges <= 0) {
            log.fine('Hot-reloading code of isolate [${isolateRef.name}] has been skipped: no significant changes.');
            continue;
          }
        }
      }

      try {
        final reloadReport = await _vmService.reloadSources(
          isolateRef.id!,
          force: force,
        );
        if (!(reloadReport.success ?? false)) {
          failedReloadReports[isolateRef] = reloadReport;
        }
        reloadReports[isolateRef] = reloadReport;
        log.finest('reloadReport for [${isolateRef.name}]: $reloadReport');
      } on vms.SentinelException catch (ex) {
        // happens when the isolate has been garbage collected in the meantime
        log.warning('Failed to reload code of isolate [${isolateRef.name}]: $ex');
      }
    }
    // Re-registering watchers below sets up file watching and is not part of the reload.
    final duration = (stopwatch..stop()).elapsed;
    final elapsed = '${duration.inMilliseconds}ms';

    if (isConfigFileChanged && !_isStopping) {
      await _registerWatchers();
    }

    // The isolate running main() is always listed with an ID and cannot be collected while the program runs,
    // so no reports means the listener vetoed it.
    if (reloadReports.isEmpty) {
      log.info('Hot-reloading code skipped because of listener veto.');
      return HotReloadResult.Skipped;
    }

    HotReloadResult notifyAfterReload(final HotReloadResult result) {
      _onAfterReload?.call(new AfterReloadContext(changes, reloadReports, result, duration: duration));
      return result;
    }

    if (failedReloadReports.isEmpty) {
      log.info('Hot-reloading code succeeded in $elapsed.');
      return notifyAfterReload(HotReloadResult.Succeeded);
    }

    if (failedReloadReports.length == reloadReports.length) {
      //{type:ReloadReport,success:false,notices:[{type:ReasonForCancelling,message:"lib/src/config.dart:32:1: Error: Expected ';' after this."}]}
      log.severe('Hot-reloading code failed after $elapsed:\n'
          ' ${failedReloadReports.values.first.json?['notices'][0]['message']}');
      return notifyAfterReload(HotReloadResult.Failed);
    }

    final failedIsolates = failedReloadReports.keys.map((i) => '${i.name}@${i.number}').join(',');
    log.severe('Hot-reloading code failed for some isolates [$failedIsolates] after $elapsed:\n'
        ' ${failedReloadReports.values.first.json?['notices'][0]['message']}');
    return notifyAfterReload(HotReloadResult.PartiallySucceeded);
  }

  Future<void> _stopWatching() async {
    if (_watchedStreams.isNotEmpty) {
      log.info('Stopping to watch paths...');
      await Future.wait<dynamic>(_watchedStreams.map((s) => s.cancel()));
      _watchedStreams.clear();
    } else {
      log.fine('Was not watching any paths.');
    }
  }

  void _onFilesModified(final List<WatchEvent> changes) {
    if (_isStopping) return;

    final configPaths = {Package.configUri?.toFilePath(), Package.graphUri?.toFilePath()};
    changes.retainWhere((ev) => ev.path.endsWith('.dart') || configPaths.contains(io.File(ev.path).absolute.path));
    if (changes.isEmpty) return;

    for (final event in changes) {
      log.info('Change detected: type=[${event.type}] path=[${event.path}]');
    }
    log.finest(changes);

    // Buffered watcher callbacks can still arrive while stop() is tearing down on
    // slower machines. Drain them in order so the VM service stays alive until the
    // last accepted automatic reload has finished.
    unawaited(_enqueueReload(() async {
      if (_isStopping) return;
      await _reloadCode(changes, false);
    }));
  }

  /**
   * Runs [reload] once all previously requested reloads have finished.
   *
   * The VM can answer a reload request that overlaps with a running one with an internal error,
   * e.g. when [reloadCode] is called right after a file change that triggers an automatic reload.
   */
  Future<T> _enqueueReload<T>(final Future<T> Function() reload) async {
    final previous = _pendingReload;
    final finished = Completer<void>();
    _pendingReload = finished.future;
    try {
      await previous;
      return await reload();
    } finally {
      // Only the operation's caller or watcher zone owns its error. Other error zones and stop() can await success.
      finished.complete();
    }
  }

  bool get isWatching => _watchedStreams.isNotEmpty;

  /**
   * Triggers reload of code from all source files.
   *
   * @param force: indicates that code from all source files should be reloaded regardless of their modification time.
   */
  Future<HotReloadResult> reloadCode({final bool force = false}) => _enqueueReload(() => _reloadCode(null, force));

  /**
   * Stops watching for changes on the file system and dispose the [HotReloader].
   *
   * After that you can't [reloadCode] anymore. Instead, you should create a new
   * [HotReloader].
   */
  Future<void> stop() async {
    _isStopping = true;
    await _stopWatching();
    await _pendingReload;
    await _vmService.dispose();
  }
}
