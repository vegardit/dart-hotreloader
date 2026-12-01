@echo off
:: SPDX-FileCopyrightText: © Vegard IT GmbH (https://vegardit.com) and contributors
:: SPDX-FileContributor: Sebastian Thomschke, Vegard IT GmbH
:: SPDX-License-Identifier: Apache-2.0
::
:: Analyze the package sources and tests, returning the first failing Dart exit code.
setlocal DisableDelayedExpansion

if "%1" == "--help" goto :display_help
if "%1" == "/?" goto :display_help

pushd "%~dp0.." || exit /b 1
call dart analyze --fatal-warnings lib
if "%errorlevel%"=="0" call dart analyze --fatal-warnings test
set "result=%errorlevel%"
popd
exit /b %result%

:display_help
  echo Checks the source code against coding guidelines.
  echo.
  echo Usage: %~nx0
  exit /b 0
