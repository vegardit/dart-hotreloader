/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-FileContributor: Sebastian Thomschke, Vegard IT GmbH
 * SPDX-License-Identifier: Apache-2.0
 */
/// Exercises programmatic and filesystem-triggered hot reloads against the running Dart VM.
library;

import 'dart:async';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:hotreloader/hotreloader.dart';
import 'package:hotreloader/src/util/docker.dart' as docker;
import 'package:logging/logging.dart' as logging;
import 'package:path/path.dart' as p;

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
  await testAutomaticReload('default', expectRoot: true);
  await fixture.expectFileReload(io.Directory.current);
  await testAutomaticReload('watchDependencies_disabled', expectRoot: false, watchDependencies: false);
  await testAutomaticReload('package_root_excluded', expectRoot: false, excludedPaths: {'./'});
  await _runDartTest('example', 'test/dependency_watch.dart');
  await testMissingPackageGraph();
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

  var callbacksTriggered = 0;
  final hotreloader = await HotReloader.create(
    automaticReload: false,
    // ignore: avoid_redundant_argument_values
    debounceInterval: Duration.zero, //
    onBeforeReload: (ctx) {
      callbacksTriggered++;
      return true;
    },
    onAfterReload: (ctx) {
      callbacksTriggered++;
    }
  );

  try {
    assert(reloadable.testfunc() == 'foo');
    await _writeReloadableDartFile("String testfunc() => 'bar';");

    // perform programmatic code reload
    assert(await hotreloader.reloadCode() == HotReloadResult.Succeeded);
    assert(reloadable.testfunc() == 'bar');
    assert(callbacksTriggered == 2);
  } finally {
    // restore initial state
    await _writeReloadableDartFile();
    assert(await hotreloader.reloadCode() == HotReloadResult.Succeeded);
    assert(reloadable.testfunc() == 'foo');

    await hotreloader.stop();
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
