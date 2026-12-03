# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).


## [Unreleased]


## [4.5.0] - 2026-12-03

### Added

- `AfterReloadContext.duration` and the reload log messages report how long a hot reload took

### Fixed

- [#28](https://github.com/vegardit/dart-hotreloader/issues/28) Dart files outside of `bin`, `lib` and `test` (e.g. the `routes` directory of Dart Frog) not being watched anymore when `watchDependencies` is `true`
- Apply `excludedPaths` to local dependencies such as `../other-package`, including paths with different casing on Windows
- Changes in local dependencies not being detected with `watcher` 1.2.0
- Keep watching explicitly included directories that link outside the package root
- Use polling watchers in Docker containers with a private cgroup v2 namespace.
- Refresh watched dependencies when pub creates a previously missing `package_graph.json`.
- Watch local development dependencies of the launched package and their regular dependencies.
- Run a programmatic `reloadCode()` after a running automatic reload instead of concurrently, which could fail with an internal VM error
- Report unexpected automatic reload errors to the watcher's Dart zone and allow later reloads and `stop()` to finish.


## [4.4.0] - 2026-04-05

### Added

- [#27](https://github.com/vegardit/dart-hotreloader/issues/27) Watching dependencies based on package graph
- [#26](https://github.com/vegardit/dart-hotreloader/issues/26) Support monorepo with pub workspace

## [4.3.0] - 2025-01-20

### Changed
- support vm_service 15.x


## [4.2.0] - 2024-02-12

### Changed
- support vm_service 14.x


## [4.1.0] - 2023-10-26

### Changed
- support vm_service 12.x and 13.x


## [4.0.0] - 2023-09-18

### Changed
- require/support Dart 3.0.0 or higher


## [3.0.6] - 2023-04-03

### Changed
- support vm_service 11.x


## [3.0.5] - 2022-07-11

### Changed
- support vm_service 9.x


## [3.0.4] - 2022-04-25

### Fixed
- [#9](https://github.com/vegardit/dart-hotreloader/issues/9) multiple directories starting with same characters are not watched


## [3.0.3] - 2022-03-20

### Fixed
- [#6](https://github.com/vegardit/dart-hotreloader/issues/6) Awaiting HotReloader.stop() causes program to wait forever

### Changed
- support vm_service 8.x


## [3.0.2] - 2022-01-04

### Changed
- support vm_service 7.x


## [3.0.1] - 2021-04-18

### Changed
- improve file watching
- replace some sync calls with async calls


## [3.0.0] - 2021-03-16

### Added
- enable null safety support

### Changed
- require Dart 2.12.0 for null safety support
- upgrade dependencies:
  - logging 1.0.0
  - path 1.8.0
  - stream_transform 2.0.0
  - vm_service 6.1.0+1
  - watcher 1.0.0


## [2.0.2] - 2020-10-19

### Added
- support version 5.x of vm_service library


## [2.0.1] - 2020-10-18

## Fixed
- `FormatException: Scheme not starting with alphabetic character` with Dart 2.9 or higher


## [2.0.0] - 2020-04-09

## Added
- watch dependencies for source code changes

### Changed
- support slightly older versions of dependencies


## [1.0.0] - 2020-04-08
- initial release
