/*
 * SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
 * SPDX-FileContributor: Sebastian Thomschke, Vegard IT GmbH
 * SPDX-License-Identifier: Apache-2.0
 */
import 'dart:convert' as convert;
import 'dart:io';

/// Cached Docker detection used to select polling watchers on Linux.
final Future<bool> isRunningInDockerContainer = Platform.isLinux
    ? hasDockerEnvironment(marker: File('/.dockerenv'), cgroup: File('/proc/1/cgroup'))
    : Future<bool>.value(false);

/// Checks Docker's root marker and falls back to the legacy cgroup path.
Future<bool> hasDockerEnvironment({required File marker, required File cgroup}) async {
  // A private cgroup v2 namespace can show the same `0::/` entry as a Linux host.
  if (marker.existsSync()) return true;
  if (!cgroup.existsSync()) {
    return false;
  }
  return cgroup
      .openRead()
      .transform(convert.utf8.decoder)
      .transform(const convert.LineSplitter())
      .any((line) => line.contains('/docker'));
}
