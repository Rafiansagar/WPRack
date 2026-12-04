@echo off
rem WP-CLI for this stack. Only paths relative to this file, so the stack
rem folder can be renamed, moved or copied anywhere and this keeps working.
setlocal
set "WPRACK_DIR=%~dp0"

set "WPRACK_PHAR=%WPRACK_DIR%wp-cli.phar"
if not exist "%WPRACK_PHAR%" set "WPRACK_PHAR=%WPRACK_DIR%..\php\wp-cli.phar"
if not exist "%WPRACK_PHAR%" (
  echo WP-CLI: wp-cli.phar not found in "%WPRACK_DIR%" 1>&2
  exit /b 1
)

set "WPRACK_PHP=%WPRACK_DIR%..\php\php.exe"
if not exist "%WPRACK_PHP%" (
  echo WP-CLI: the stack's PHP is missing: "%WPRACK_PHP%". Run Setup first. 1>&2
  exit /b 1
)

"%WPRACK_PHP%" "%WPRACK_PHAR%" %*
exit /b %ERRORLEVEL%
