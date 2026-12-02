/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-FileContributor: Sebastian Thomschke, Vegard IT GmbH
 * SPDX-License-Identifier: Apache-2.0
 */
/// Exercises programmatic and filesystem-triggered hot reloads against the running Dart VM.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:hotreloader/hotreloader.dart';
import 'package:hotreloader/src/util/docker.dart' as docker;
import 'package:logging/logging.dart' as logging;
import 'package:path/path.dart' as p;
import 'package:vm_service/vm_service.dart' show RPCError;

import 'reloadable.dart' as reloadable;
import 'watch_fixture.dart' as fixture;

final log = new logging.Logger('hotreloader.test');

Future<void> _writeReloadableDartFile([String content = "String testfunc() => 'foo';"]) async {
  // waiting for two seconds so that the modification timestamp will be different on
  // filesystems with seconds-only precision
  await Future<void>.delayed(const Duration(seconds: 2));
  final dartFile = new io.File('test/reloadable.dart');
  log.info('Writing to [${dartFile.path}]: $content');
  await dartFile.writeAsString('${content}\n', flush: true);
}

/* cannot use "pub run test" with hot reload as it results in:
 * kernel-service: Error: Unhandled exception:
 * Bad state: No element
 * #0      Iterable.first (dart:core/iterable.dart:520:7)
 * #1      MappedIterable.first (dart:_internal/iterable.dart:374:31)
 * #2      lookupOrBuildNewIncrementalCompiler (file:///C:/b/s/w/ir/cache/builder/sdk/pkg/vm/bin/kernel_service.dart:400:45)
 * #3      _processLoadRequest (file:///C:/b/s/w/ir/cache/builder/sdk/pkg/vm/bin/kernel_service.dart:679:22)
 * #4      _RawReceivePortImpl._handleMessage (dart:isolate-patch/isolate_patch.dart:174:12)
 *
 * Unhandled exception:
 * Bad state: No element
 * #0      Iterable.first (dart:core/iterable.dart:520:7)
 * #1      MappedIterable.first (dart:_internal/iterable.dart:374:31)
 * #2      lookupOrBuildNewIncrementalCompiler (file:///C:/b/s/w/ir/cache/builder/sdk/pkg/vm/bin/kernel_service.dart:400:45)
 * #3      _processLoadRequest (file:///C:/b/s/w/ir/cache/builder/sdk/pkg/vm/bin/kernel_service.dart:679:22)
 * #4      _RawReceivePortImpl._handleMessage (dart:isolate-patch/isolate_patch.dart:174:12)
 */
Future<void> main() async {
  logging.hierarchicalLoggingEnabled = true;
  logging.Logger.root.onRecord.listen((record) => print(// ignore: avoid_print
      '${record.time} ${record.level.name} [${Isolate.current.debugName}] ${record.loggerName}: ${record.message}' //
      ));

  HotReloader.logLevel = logging.Level.FINEST;

  await testDockerDetection();
  await testProgrammaticReload();
  await testOverlappingReloads();
  await testUnawaitedReloadFailure();
  for (final next in _AfterFailure.values) {
    await _testAutomaticReloadFailure(next);
  }
  await testAutomaticReload('default', expectRoot: true);
  await fixture.expectFileReload(io.Directory.current);
  await testAutomaticReload('watchDependencies_disabled', expectRoot: false, watchDependencies: false);
  await testAutomaticReload('package_root_excluded', expectRoot: false, excludedPaths: {'./'});
  await _runDartTest('example', 'test/dependency_watch.dart');
  await testMissingPackageGraph();
  await testDevDependencyGraph();
  if (io.Platform.isLinux) await testLinkedLib();

  log.info('*** ALL TESTS COMPLETED.***');
  io.exit(0);
}

Future<void> testDockerDetection() async {
  final directory = await io.Directory.systemTemp.createTemp('hotreloader-docker-');
  try {
    final marker = io.File(p.join(directory.path, '.dockerenv'));
    final cgroup = io.File(p.join(directory.path, 'cgroup'));
    Future<bool> detected() => docker.hasDockerEnvironment(marker: marker, cgroup: cgroup);

    assert(!await detected(), 'Missing Docker markers');
    await cgroup.writeAsString('1:cpu:/docker/example\n');
    assert(await detected(), 'Legacy Docker cgroup without .dockerenv');
    await cgroup.writeAsString('0::/\n');
    assert(!await detected(), 'A host cgroup root alone must not select polling');
    await marker.create();
    assert(await detected(), 'Docker with a private cgroup v2 namespace');
  } finally {
    await directory.delete(recursive: true);
  }
}

Future<void> testProgrammaticReload() async {
  log.info('TEST: test_programmatic_reload...');

  // The before-reload listener runs inside the measured interval. Blocking it during the first reload for
  // longer than a reload usually takes gives the reported duration a lower bound that a timer started after
  // the listener would miss, unless the reload itself took that long.
  const listenerDelay = Duration(seconds: 1);
  var callbacksTriggered = 0;
  Duration? reloadDuration;
  final hotreloader = await HotReloader.create(
    automaticReload: false,
    // ignore: avoid_redundant_argument_values
    debounceInterval: Duration.zero, //
    onBeforeReload: (ctx) {
      callbacksTriggered++;
      if (reloadDuration == null) io.sleep(listenerDelay);
      return true;
    },
    onAfterReload: (ctx) {
      callbacksTriggered++;
      reloadDuration = ctx.duration;
    }
  );

  try {
    assert(reloadable.testfunc() == 'foo');
    await _writeReloadableDartFile("String testfunc() => 'bar';");

    // perform programmatic code reload
    assert(await hotreloader.reloadCode() == HotReloadResult.Succeeded);
    assert(reloadable.testfunc() == 'bar');
    assert(callbacksTriggered == 2);
    assert((reloadDuration ?? Duration.zero) >= listenerDelay, 'Unexpected reload duration: $reloadDuration');
  } finally {
    // restore initial state
    await _writeReloadableDartFile();
    assert(await hotreloader.reloadCode() == HotReloadResult.Succeeded);
    assert(reloadable.testfunc() == 'foo');

    await hotreloader.stop();
  }
}

/// A reload requested while another one is still running, e.g. a programmatic reload right after
/// a file change, must wait for it. The VM occasionally answers overlapping reload requests with
/// an internal error, which is too rare to assert on directly, so the order of the callbacks is checked.
Future<void> testOverlappingReloads() async {
  log.info('TEST: test_overlapping_reloads...');

  final callbacks = <String>[];
  final hotreloader = await HotReloader.create(
    automaticReload: false,
    onBeforeReload: (ctx) {
      callbacks.add('before');
      return true;
    },
    onAfterReload: (ctx) => callbacks.add('after'),
  );
  try {
    await _writeReloadableDartFile("String testfunc() => 'bar';");
    final results = await Future.wait([hotreloader.reloadCode(), hotreloader.reloadCode()]);
    assert(results.every((result) => result == HotReloadResult.Succeeded), 'Unexpected results: $results');
    assert(callbacks.join(',') == 'before,after,before,after', 'Reloads overlapped: $callbacks');
    assert(reloadable.testfunc() == 'bar');
  } finally {
    try {
      await _writeReloadableDartFile();
      assert(await hotreloader.reloadCode() == HotReloadResult.Succeeded);
      assert(reloadable.testfunc() == 'foo');
    } finally {
      await hotreloader.stop();
    }
  }
}

/// A caller that does not await [HotReloader.reloadCode] must still learn about a failed reload
/// through the error handler of its zone.
Future<void> testUnawaitedReloadFailure() async {
  log.info('TEST: test_unawaited_reload_failure...');

  final hotreloader = await HotReloader.create(automaticReload: false);
  // reloading fails after the VM service connection has been disposed
  await hotreloader.stop();

  final errors = <Object>[];
  await runZonedGuarded(() async {
    unawaited(hotreloader.reloadCode());
    await Future<void>.delayed(const Duration(seconds: 1));
  }, (error, stack) => errors.add(error));
  assert(errors.length == 1, 'Expected the failed reload to be reported once: $errors');
}

enum _AfterFailure { sameZoneReload, crossZoneReload, stop }

Future<void> _testAutomaticReloadFailure(final _AfterFailure next) async {
  log.info('TEST: test_automatic_reload_failure (${next.name})...');
  const timeout = Duration(seconds: 15);
  final parentZone = Zone.current;
  final failure = StateError('automatic reload failed');
  final errors = <Object>[];
  final directory = await io.Directory('test').absolute.createTemp('hotreloader-failure-');
  final trigger = io.File(p.join(directory.path, 'trigger.dart'));

  Future<void> exercise() async {
    // Removing an existing file produces one event, so another automatic reload cannot replace the failed one.
    await trigger.writeAsString('// Watcher fixture\n');
    final triggered = Completer<void>();
    late final Future<HotReloadResult> successor;
    late final HotReloader reloader;
    reloader = await HotReloader.create(
      watchDependencies: false,
      debounceInterval: Duration.zero,
      onBeforeReload: (ctx) {
        final event = ctx.event;
        if (event == null) return true;
        if (!p.equals(event.path, trigger.path) || triggered.isCompleted) return false;
        if (next != _AfterFailure.stop) {
          final caller = next == _AfterFailure.crossZoneReload ? parentZone : Zone.current;
          successor = caller.run(() => reloader.reloadCode());
        }
        triggered.complete();
        throw failure;
      },
    );
    try {
      await trigger.delete();
      await triggered.future.timeout(timeout);
      if (next != _AfterFailure.stop) {
        final result = await successor.timeout(timeout);
        assert(result == HotReloadResult.Succeeded, 'Queued reload returned $result');
      }
    } finally {
      await reloader.stop().timeout(timeout);
    }

    if (next == _AfterFailure.stop) {
      try {
        await reloader.reloadCode().timeout(timeout);
      } catch (error) {
        // Older vm_service clients write to the closed WebSocket.
        if (error is StateError && error.message == 'StreamSink is closed') return;
        if (error is RPCError && error.message == 'Service connection disposed') return;
        rethrow;
      }
      throw StateError('The VM service still accepts requests after stop()');
    }
  }

  try {
    // Forward test failures to the driver. Only unhandled watcher errors belong in the zone's error list.
    final done = Completer<void>();
    runZonedGuarded(() {
      unawaited(exercise().then(done.complete, onError: done.completeError));
    }, (error, stack) => errors.add(error));
    await done.future;
    assert(errors.length == 1 && identical(errors.single, failure), 'Expected only the watcher failure: $errors');
  } finally {
    await directory.delete(recursive: true);
  }
}

Future<void> testAutomaticReload(
  final String name, {
  required final bool expectRoot,
  final bool watchDependencies = true,
  final Set<String>? excludedPaths,
}) async {
  log.info('TEST: test_automatic_reload ($name)...');

  final paths = <String>{};
  final control = io.File('test/reloadable.dart');
  final reloaded = new Completer<void>();
  final hotreloader = await fixture.startTestReloader(
    paths,
    watchDependencies: watchDependencies,
    excludedPaths: excludedPaths,
    onAfterReload: (ctx) {
      if (!reloaded.isCompleted && fixture.hasFileEvent(ctx, control)) reloaded.complete();
    },
  );

  try {
    // Registration is complete at startup. The order of later file events cannot prove an exclusion.
    assert(fixture.watchersCovering(paths, io.Directory.current) == (expectRoot ? 1 : 0), 'Unexpected paths: $paths');
    assert(fixture.watchersCovering(paths, control.parent) == 1,
        'Expected exactly one watcher covering the control file: $paths');
    assert(reloadable.testfunc() == 'foo');
    await _writeReloadableDartFile("String testfunc() => 'bar';");

    // wait for automatic code reload
    await reloaded.future.timeout(const Duration(seconds: 15));
    assert(reloadable.testfunc() == 'bar');
  } finally {
    try {
      await _writeReloadableDartFile();
      assert(await hotreloader.reloadCode() == HotReloadResult.Succeeded);
      assert(reloadable.testfunc() == 'foo');
    } finally {
      await hotreloader.stop();
    }
  }
}

Future<void> testLinkedLib() async {
  final temp = await io.Directory.systemTemp.createTemp('hotreloader-linked-lib-');
  try {
    final app = await io.Directory(p.join(temp.path, 'app')).create();
    final target = await io.Directory(p.join(temp.path, 'external')).create();
    await io.Link(p.join(app.path, 'lib')).create(target.path);
    await io.File(p.join(app.path, 'pubspec.yaml')).writeAsString('name: linked_lib_fixture\n');
    // The copy belongs to no package of the reused package config and would be compiled with the newest
    // language version of the SDK, which rejects `final` parameters. Pin the language version of this package.
    final probe = await io.File('test/watch_fixture.dart').readAsString();
    await io.File(p.join(app.path, 'probe.dart')).writeAsString('// @dart=3.0\n$probe');
    // Reuse the resolved dependencies. Package.init finds this app by its entry point and pubspec.
    await _runDartTest(app.path, 'probe.dart', packageConfig: await Isolate.packageConfig);
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<void> testMissingPackageGraph() async {
  // A sibling of .dart_tool preserves the config's relative package URIs and leaves pub's files untouched.
  final metadata = await io.Directory('example').absolute.createTemp('hotreloader-graph-');
  try {
    final config = await io.File('example/.dart_tool/package_config.json')
        .copy(p.join(metadata.path, 'graph_test_config.json'));
    await _runDartTest('example', 'test/dependency_watch.dart',
        packageConfig: config.uri, args: ['--create-graph']);
  } finally {
    await metadata.delete(recursive: true);
  }
}

Future<void> testDevDependencyGraph() async {
  final temp = await io.Directory.systemTemp.createTemp('hotreloader-dev-deps-');
  try {
    // Package.init finds the launched package by comparing the script URI with the package URIs literally.
    // The VM derives the script URI from the physical working directory, while the temp directory of macOS
    // is reached through a symlink. Build every path from the physical location so both spellings agree.
    final workspace = io.Directory(await temp.resolveSymbolicLinks());
    final metadata = await io.Directory(p.join(workspace.path, '.dart_tool')).create();
    final configUri = (await Isolate.packageConfig)!;
    final config = jsonDecode(await io.File.fromUri(configUri).readAsString()) as Map<String, dynamic>;
    final packages = (config['packages'] as List).cast<Map<String, dynamic>>();
    // The copied config must still resolve the probe's imports from its new directory.
    for (final package in packages) {
      package['rootUri'] = configUri.resolve(package['rootUri'] as String).toString();
    }
    // Keep the type arguments on the map and the empty lists below. Newer analyzers call them redundant,
    // but Dart 3.0.0 still enforces `implicit-dynamic: false` and CI analyzes the tests with it.
    for (final name in ['app', 'helper', 'shared', 'helper_tool', 'tool_dep']) {
      await io.Directory(p.join(workspace.path, name)).create();
      packages.add(
          <String, dynamic>{'name': name, 'rootUri': '../$name/', 'packageUri': 'lib/', 'languageVersion': '3.0'});
    }
    final configFile = await io.File(p.join(metadata.path, 'package_config.json')).writeAsString(jsonEncode(config));
    await io.File(p.join(metadata.path, 'package_graph.json')).writeAsString(jsonEncode({
      'roots': ['app', 'helper'],
      'packages': [
        {'name': 'app', 'dependencies': <String>[], 'devDependencies': ['helper', 'path']},
        {'name': 'helper', 'dependencies': ['shared'], 'devDependencies': ['helper_tool']},
        {'name': 'shared', 'dependencies': <String>[]},
        {'name': 'helper_tool', 'dependencies': <String>[]},
        // The copied config resolves path from the pub cache. Only a local package below such a
        // development dependency shows whether its dependency tree was followed.
        {'name': 'path', 'dependencies': ['tool_dep']},
        {'name': 'tool_dep', 'dependencies': <String>[]},
      ],
    }));
    final app = p.join(workspace.path, 'app');
    await io.File(p.join(app, 'pubspec.yaml')).writeAsString('name: app\n');
    await io.File('test/watch_fixture.dart').copy(p.join(app, 'probe.dart'));
    await _runDartTest(app, 'probe.dart', packageConfig: configFile.uri, args: ['--dev-dependencies']);
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<void> _runDartTest(
  final String directory,
  final String script, {
  final Uri? packageConfig,
  final List<String> args = const [],
}) async {
  log.info('TEST: $script in [$directory]...');
  final result = await io.Process.run(io.Platform.resolvedExecutable, [
    '--enable-asserts',
    '--enable-vm-service=0',
    if (packageConfig != null) '--packages=$packageConfig',
    script,
    ...args,
  ], workingDirectory: directory);
  if (result.exitCode != 0) {
    throw StateError('$script exited with ${result.exitCode}\n${result.stdout}\n${result.stderr}');
  }
}
