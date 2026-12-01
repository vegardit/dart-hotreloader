/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-License-Identifier: Apache-2.0
 */
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../../test/watch_fixture.dart' as fixture;

/// Checks registration, event delivery and graph updates for the example's real path dependency.
Future<void> main(final List<String> args) async {
  final dependency = Directory('dummylib_v1').absolute;
  // Both the example and its hotreloader dependency otherwise watch ancestors of dummylib_v1.
  final exclusions = {'.', '..'};
  if (args.contains('--create-graph')) {
    final config = await Isolate.packageConfig;
    if (config == null || config.pathSegments.last != 'graph_test_config.json') {
      throw StateError('Graph creation requires the disposable package config from the test driver.');
    }
    await _checkGraphCreation(File.fromUri(config.resolve('package_graph.json')), dependency, exclusions);
    return;
  }
  final paths = await fixture.expectFileReload(dependency, excludedPaths: exclusions);
  assert(paths.contains(dependency.path), 'Expected the normalized dependency path, got $paths');

  paths.clear();
  exclusions.add(Platform.isWindows ? 'DUMMYLIB_V1' : 'dummylib_v1');
  final reloader = await fixture.startTestReloader(paths, excludedPaths: exclusions);
  try {
    assert(fixture.watchersCovering(paths, dependency) == 0, 'Excluded dependency still watched: $paths');
  } finally {
    await reloader.stop();
  }
}

Future<void> _checkGraphCreation(final File graph, final Directory dependency, final Set<String> exclusions) async {
  final paths = <String>{};
  final graphReloaded = Completer<void>();
  final reloader = await fixture.startTestReloader(paths, excludedPaths: exclusions, onAfterReload: (ctx) {
    if (!graphReloaded.isCompleted && fixture.hasFileEvent(ctx, graph)) graphReloaded.complete();
  });
  final registration = fixture.recordWatchPaths(paths);
  try {
    assert(paths.contains(dependency.path), 'Expected the package-config fallback to watch the dependency: $paths');
    paths.clear();
    // Publish a complete graph, without changing package_config.json or any Dart source.
    final pending = await File('${graph.path}.tmp')
        .writeAsString('{"packages":[{"name":"hotreloader_example","dependencies":[]}]}');
    await pending.rename(graph.path);
    await graphReloaded.future.timeout(const Duration(seconds: 15));
    assert(paths.contains(graph.path), 'Expected the new graph to get its own file watcher: $paths');
    assert(fixture.watchersCovering(paths, dependency) == 0, 'Omitted dependency is still watched: $paths');
  } finally {
    await registration.cancel();
    await reloader.stop();
  }
}
