/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-License-Identifier: Apache-2.0
 */
import 'dart:io';

import '../../test/watch_fixture.dart' as fixture;

/// Checks registration, event delivery and exclusion for the example's real path dependency.
Future<void> main() async {
  final dependency = Directory('dummylib_v1').absolute;
  // Both the example and its hotreloader dependency otherwise watch ancestors of dummylib_v1.
  final exclusions = {'.', '..'};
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
