# hotreloader (Dart)

[![Build Status](https://github.com/vegardit/dart-hotreloader/workflows/Build/badge.svg "GitHub Actions")](https://github.com/vegardit/dart-hotreloader/actions?query=workflow%3ABuild)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
[![Pub Package](https://img.shields.io/pub/v/hotreloader.svg)](https://pub.dev/packages/hotreloader)

1. [What is it?](#what-is-it)
1. [Requirements](#requirements)
1. [How to use](#how-to-use)
   1. [Getting started](#getting-started)
   1. [Configuration](#configuration)
   1. [Which files are watched](#which-files-are-watched)
   1. [Reloading from the keyboard](#reloading-from-the-keyboard)
   1. [Watching non-Dart files](#watching-non-dart-files)
1. [What a hot reload changes](#what-a-hot-reload-changes)
1. [Logging](#logging)
1. [Alternatives](#alternatives)
1. [Changelog / Version History](#changelog)
1. [License](#license)


## <a name="what-is-it"></a>What is it?

This [Dart](https://dart.dev) library provides a code reloading service that monitors the source files of a Dart project on the local file system for changes
and automatically applies them using the Dart VM's [hot reload](https://github.com/dart-lang/sdk/wiki/Hot-reload) capabilities to the running Dart process.


## <a name="requirements"></a>Requirements

hotreloader 4.x requires [Dart SDK](https://dart.dev/resources/language/evolution#dart-3-0) **3.0.0** or higher.

hotreloader 3.x requires [Dart SDK](https://dart.dev/resources/language/evolution#dart-2-12) **2.12.0** or higher.

hotreloader 1.x-2.x requires [Dart SDK](https://dart.dev/resources/language/evolution#dart-2-6) **2.6.0** or higher.


## <a name="how-to-use"></a>How to use

### <a name="getting-started"></a>Getting started

1. Add hotreloader to your dev dependencies using this command

   ```sh
   dart pub add --dev hotreloader
   ```

   or by adding this to your `pubspec.yaml`:

   ```yaml
   dev_dependencies:
     hotreloader: ^4.3.0
   ```

1. Enable hot reloading in your entry point dart file, e.g. `bin/main.dart`

   ```dart
   import 'package:hotreloader/hotreloader.dart';

   Future<void> main(List<String> args) async {

     // instantiate a reloader that monitors the project's source code folders for changes
     final reloader = await HotReloader.create();

     // ... your other code

     // cleanup
     await reloader.stop();
   }
   ```

1. Run the dart program using the Dart VM with the `--enable-vm-service` flag enabled, e.g.

   ```bash
   dart --enable-vm-service bin/main.dart
   ```

1. You can now change the Dart files of your project and the changes should be applied to the running process.
   See [What a hot reload changes](#what-a-hot-reload-changes) for code that keeps its old behavior.

### <a name="configuration"></a>Configuration

The reloader service can be further customized, e.g.

```dart
import 'package:hotreloader/hotreloader.dart';

Future<void> main(List<String> args) async {

  final reloader = await HotReloader.create(
    debounceInterval: Duration(seconds: 2), // wait up to 2 seconds after file change before reloading
    onBeforeReload: (ctx) =>
      ctx.isolate.name != 'foobar' && // never reload the isolate named 'foobar'
      (ctx.event?.path.contains('/mymodel/') ?? true), // only perform reload when dart files under ../mymodel/ are changed
    onAfterReload: (ctx) => print('Hot-reload result: ${ctx.result} in ${ctx.duration.inMilliseconds}ms')
  );

  // ... your other code

  await reloader.reloadCode(); // programmatically trigger code reload

  // ... your other code

  // cleanup
  await reloader.stop();
}
```

### <a name="which-files-are-watched"></a>Which files are watched

Only changes to Dart files (`*.dart`) trigger a reload. By default, hotreloader watches:

- the whole directory of the package your program was started from. This includes directories outside of
  `bin`, `lib` and `test`, e.g. a `routes` directory.
- local packages your package depends on, i.e. path dependencies and packages of the same
  [pub workspace](https://dart.dev/tools/pub/workspaces). Packages in the pub cache are never watched.

When dependencies change, e.g. after `dart pub get`, the watched directories are updated.

Two parameters of `HotReloader.create()` change what is watched:

- `watchDependencies: false` watches only the `bin`, `lib` and `test` directories of your package.
- `excludedPaths` removes directories from the list above. The paths are relative to the **project root**: the directory
  of your package, or the workspace root if your package is part of a pub workspace.

A watched directory reports changes of all files below it. Excluding a subdirectory therefore has no effect as long as
one of its parent directories is watched. This is why the package directory itself must be excluded to stop watching
`test`:

| Goal | Standalone package | Workspace member at `apps/api` |
|---|---|---|
| Watch only `bin`, `lib` and `test`, and local dependencies | `{'./'}` | `{'apps/api'}` |
| Watch only `bin` and `lib`, and local dependencies | `{'./', 'test'}` | `{'apps/api', 'apps/api/test'}` |
| Ignore changes in one local dependency | `{'../other-package'}` | `{'packages/other-package'}` |

```dart
final reloader = await HotReloader.create(
  // watch bin and lib of this package and its local dependencies, but not test or other directories
  excludedPaths: {'./', 'test'},
);
```

To see which directories are watched, set the log level to `CONFIG` as shown under [Logging](#logging).
Each watched path is logged as `Watching [<path>] with [<watcher type>]...`.

Inside a Docker container the directories are polled at the `debounceInterval`, because file change events
may not arrive for mounted folders.

### <a name="reloading-from-the-keyboard"></a>Reloading from the keyboard

To reload by hand, e.g. by typing `r` and pressing Enter:

```dart
import 'dart:convert';
import 'dart:io';

import 'package:hotreloader/hotreloader.dart';

Future<void> main() async {
  final reloader = await HotReloader.create();

  // type "r" and press Enter to reload
  final commands = stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .where((line) => line.trim() == 'r')
      .asyncMap((_) => reloader.reloadCode())
      .listen(
        (result) => print('Hot reload: ${result.name}'),
        onError: (Object error) => print('Reload command failed: $error'),
      );

  // ... your other code

  // cleanup: stop reading stdin first, otherwise the program keeps running
  await commands.cancel();
  await reloader.stop();
}
```

A program can listen to `stdin` only once. If your program already reads `stdin`, call `reloader.reloadCode()` from that code instead.

### <a name="watching-non-dart-files"></a>Watching non-Dart files

hotreloader ignores changes to files other than Dart code, e.g. configuration files or templates.
To react to such changes, add [watcher](https://pub.dev/packages/watcher) to your dependencies and watch them
yourself, here with `loadConfig()` standing for your own code that reads and parses the file:

```dart
import 'package:watcher/watcher.dart';

// re-read the configuration when a YAML file in config/ changes
final configChanges = DirectoryWatcher('config')
    .events
    .where((event) => event.path.endsWith('.yaml'))
    .asyncMap((_) => loadConfig())
    .listen(
      (loaded) => config = loaded,
      // e.g. a typo in the file: keep the last valid configuration
      onError: (Object error) => print('Config not reloaded: $error'),
    );

// cleanup: stop watching, otherwise the program keeps running
await configChanges.cancel();
```

Inside a Docker container with a mounted source folder, use `PollingDirectoryWatcher` instead, because file
events may not arrive there.


## <a name="what-a-hot-reload-changes"></a>What a hot reload changes

A hot reload replaces the code of the running program and keeps its state.
Changed code runs the next time a function or method is called. Code that has already run is not run again,
so the following keep their old behavior after a reload:

- `main()` and other setup code, including what it created, e.g. a routing table
- the code inside closures created before the reload, e.g. the route handlers stored in that table.
  Functions that such a closure calls, and stored references to named functions, run the new code.
- global and static variables whose initializer has already run
- functions that are running during the reload, e.g. a server loop that handles requests with `await for`

To make your changes take effect:

1. Move code you want to change out of long-running loops into functions that the loop calls.
   Restart the program once after this change. Later changes to the called functions apply on their next call.
1. In `onAfterReload`, rebuild values that your setup code created from code you change, e.g. the routing table.

```dart
import 'dart:io';

import 'package:hotreloader/hotreloader.dart';

typedef Handler = void Function(HttpRequest request);

// Created by main(), so a reload does not change it. onAfterReload creates it again.
late Map<String, Handler> routes;

Map<String, Handler> createRoutes() => {
  '/': (request) => request.response.write('Hello world'),
  '/time': (request) => request.response.write(DateTime.now()),
};

Future<void> main() async {
  routes = createRoutes();
  final reloader = await HotReloader.create(
    onAfterReload: (ctx) {
      // new closures pick up added routes and changed handlers
      if (ctx.result == HotReloadResult.Succeeded) routes = createRoutes();
    },
  );

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8080);
  await for (final request in server) {
    // This running loop keeps its old code. Changes to handleRequest() apply to the next request.
    await handleRequest(request);
  }
  await reloader.stop();
}

Future<void> handleRequest(HttpRequest request) async {
  final handler = routes[request.uri.path];
  if (handler == null) {
    request.response.statusCode = HttpStatus.notFound;
  } else {
    handler(request);
  }
  await request.response.close();
}
```

Files other than Dart code, e.g. configuration files or templates, are not reloaded.
To react to changes of such files, see [Watching non-Dart files](#watching-non-dart-files).


## <a name="logging"></a>Logging

This library uses the [logging](https://pub.dev/packages/logging) package for logging.

You can configure the logging framework and change the [log-level](https://github.com/dart-lang/logging/blob/master/lib/src/level.dart) programmatically like this:

```dart
import 'dart:io' as io;
import 'dart:isolate';
import 'package:hotreloader/hotreloader.dart';
import 'package:logging/logging.dart' as logging;

Future<void> main() async {
  logging.hierarchicalLoggingEnabled = true;
  // print log messages to stdout/stderr
  logging.Logger.root.onRecord.listen((msg) =>
    (msg.level < logging.Level.SEVERE ? io.stdout : io.stderr)
    .write('${msg.time} ${msg.level.name} [${Isolate.current.debugName}] ${msg.loggerName}: ${msg.message}\n')
  );


  HotReloader.logLevel = logging.Level.CONFIG;

  final reloader = await HotReloader.create();

  // ... your other code

  // cleanup
  await reloader.stop();
}
```


## <a name="alternatives"></a>Alternatives

hotreloader is a framework-agnostic library that runs inside your process. It finds the directories to watch by itself
(including local path dependencies and pub workspaces), debounces file changes and reloads all isolates.

Other packages for hot reloading on the Dart VM (as of 12/2026):

| Package | GitHub stars | Last release | Dart 3 | How it differs from hotreloader |
|---|--:|---|---|---|
| [angel3_hot](https://pub.dev/packages/angel3_hot) | [178](https://github.com/dart-backend/angel)¹ | 10/2026 | yes | Only for [Angel3](https://pub.dev/packages/angel3_framework) servers. You pass it a server factory and the paths to watch, and it starts the server for you. |
| [angel_hot](https://pub.dev/packages/angel_hot) | [11](https://github.com/angel-dart-archive/hot) | 05/2019 | no | The predecessor of angel3_hot, for Angel 2 servers. Its repository is archived. |
| [hmr](https://pub.dev/packages/hmr) | [4](https://github.com/LeadcodeDev/hmr) | 05/2026 | yes | A command-line runner, not a library: `hmr` starts your app as a child process, so your code needs no changes. It falls back to a full restart when a change cannot be hot reloaded. Watched files are set with globs in `pubspec.yaml`. |
| [jaguar_hotreload](https://pub.dev/packages/jaguar_hotreload) | [9](https://github.com/Jaguar-dart/jaguar_hotreload) | 02/2019 | no | An in-process library, but every path, glob or package to watch must be registered by hand. |
| [recharge](https://pub.dev/packages/recharge) | [51](https://github.com/ajinasokan/recharge) | 04/2022 | yes | An in-process library like hotreloader, but it watches a single directory you name, reloads only the first isolate and does not debounce changes. |
| [reloader](https://pub.dev/packages/reloader) | [1](https://github.com/0xff00ff/reloader) | 01/2019 | no | A command-line runner that kills and restarts your program on every change instead of hot reloading it, so in-memory state is lost. |

¹ Stars of the whole Angel3 monorepo, not just the hot reloading package.


## <a name="changelog"></a>Changelog / Version History

This project maintains a [changelog](CHANGELOG.md) and adheres to [Semantic Versioning](https://semver.org) and [Keep a CHANGELOG](https://keepachangelog.com)


## <a name="license"></a>License

All files are released under the [Apache License 2.0](LICENSE).

Individual files contain the following tag instead of the full license text:
```
SPDX-License-Identifier: Apache-2.0
```

This enables machine processing of license information based on the SPDX License Identifiers that are available here: https://spdx.org/licenses/.