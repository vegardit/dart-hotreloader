/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-License-Identifier: Apache-2.0
 */
/// Observes watcher registration and file-triggered reloads in the package running the test.
library;

import 'dart:async';
import 'dart:io';

import 'package:hotreloader/hotreloader.dart' as hot;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

StreamSubscription<LogRecord> recordWatchPaths(final Set<String> watchPaths) {
  if (!hot.log.isLoggable(Level.CONFIG)) Logger.root.level = Level.CONFIG;
  final registration = RegExp(r'^Watching \[(.*)\] with \[');
  return hot.log.onRecord.listen((record) {
    final match = registration.firstMatch(record.message);
    if (match != null) watchPaths.add(match.group(1)!);
  });
}

Future<hot.HotReloader> startTestReloader(
  final Set<String> watchPaths, {
  final bool watchDependencies = true,
  final Set<String>? excludedPaths,
  final void Function(hot.AfterReloadContext)? onAfterReload,
}) async {
  final subscription = recordWatchPaths(watchPaths);
  try {
    return await hot.HotReloader.create(
      debounceInterval: Duration.zero,
      watchDependencies: watchDependencies,
      excludedPaths: excludedPaths,
      onAfterReload: onAfterReload,
    );
  } finally {
    await subscription.cancel();
  }
}

bool hasFileEvent(final hot.AfterReloadContext ctx, final File file) =>
    ctx.events?.any((event) => p.equals(event.path, file.absolute.path)) ?? false;

int watchersCovering(final Set<String> paths, final Directory directory) {
  final target = directory.absolute.path;
  return paths.where((path) => p.equals(path, target) || p.isWithin(path, target)).length;
}

Future<Set<String>> expectFileReload(final Directory parent, {final Set<String>? excludedPaths}) async {
  // Only this invocation owns the directory that teardown deletes.
  final directory = await parent.createTemp('hotreloader-test-');
  try {
    final file = File(p.join(directory.path, 'fixture.dart'));
    final reloaded = Completer<hot.HotReloadResult>();
    final paths = <String>{};
    final reloader = await startTestReloader(paths, excludedPaths: excludedPaths, onAfterReload: (ctx) {
      if (!reloaded.isCompleted && hasFileEvent(ctx, file)) reloaded.complete(ctx.result);
    });
    try {
      await file.writeAsString('// Hot reload fixture\n', flush: true);
      final result = await reloaded.future.timeout(const Duration(seconds: 15));
      assert(result == hot.HotReloadResult.Succeeded);
      return paths;
    } finally {
      await reloader.stop();
    }
  } finally {
    await directory.delete(recursive: true);
  }
}

// The test driver runs this entry point inside disposable packages.
Future<void> main(final List<String> args) async {
  if (args.contains('--dev-dependencies')) {
    final workspace = Directory.current.parent;
    final paths = await expectFileReload(Directory(p.join(workspace.path, 'helper')));
    assert(watchersCovering(paths, Directory(p.join(workspace.path, 'shared'))) == 1,
        'Expected coverage of the helper dependency: $paths');
    assert(watchersCovering(paths, Directory(p.join(workspace.path, 'helper_tool'))) == 0,
        'Unexpected coverage of the helper dev dependency: $paths');
    assert(watchersCovering(paths, Directory(p.join(workspace.path, 'tool_dep'))) == 0,
        'Unexpected coverage below a pub-cached dev dependency: $paths');
    return;
  }
  final paths = await expectFileReload(Directory('lib'));
  assert(watchersCovering(paths, Directory.current) == 1, 'Expected a package root watcher: $paths');
}
