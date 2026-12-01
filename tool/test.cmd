@echo off
:: SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
:: SPDX-FileContributor: Sebastian Thomschke, Vegard IT GmbH
:: SPDX-License-Identifier: Apache-2.0
::
:: Run the hot-reload suite from its package root and return the Dart exit code.
setlocal DisableDelayedExpansion

if "%1" == "--help" goto :display_help
if "%1" == "/?" goto :display_help

pushd "%~dp0.." || exit /b 1
call dart --enable-asserts --enable-vm-service test\hotreloader_test.dart
set "result=%errorlevel%"
popd
exit /b %result%

:display_help
  echo Executes the test cases of test/hotreloader_test.dart
  echo.
  echo Usage: %~nx0
  exit /b 0
