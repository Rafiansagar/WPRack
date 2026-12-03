#!/bin/sh
# ===========================================================================
#  WPRack Control Panel - launcher (Linux)
#  Opens the Control Panel window: electron/wprack (portable Electron) with
#  the dashboard, backed by PowerShell 7. The stack itself runs in Docker.
#  First run only, in this terminal:
#    - PowerShell 7, if it is not installed, is downloaded into runtime/pwsh
#      (Microsoft's official build, checked against its SHA-256)
#    - Electron is downloaded into electron/ (scripts/helper/get-electron.ps1)
#  If Electron can't be had, the dashboard opens in the default browser.
#  Nothing is installed in the system. Any arguments go to the window
#  (--startup: started at sign-in).
# ===========================================================================
BASE=$(cd "$(dirname "$0")" && pwd)

# In the docker group (the dashboard's Fix Docker access adds it) but this
# session began before that: run with the group now, not after the next sign-in.
if [ -z "$WPRACK_SG" ] && command -v docker >/dev/null 2>&1 && command -v sg >/dev/null 2>&1 \
   && ! id -nG | tr ' ' '\n' | grep -qx docker \
   && getent group docker | cut -d: -f4 | tr ',' '\n' | grep -qx "$(id -un)"; then
  export WPRACK_SG=1
  q() { printf "'%s'" "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }
  cmd="exec sh $(q "$BASE/control-panel.sh")"
  for a in "$@"; do cmd="$cmd $(q "$a")"; done
  exec sg docker -c "$cmd"
fi

PWSH_VERSION=7.7.0
PWSH_SHA_x64=c89d9c682d2c403dfe726f3df948e359675235a5bd6fab535776de69729ca0cb
PWSH_SHA_arm64=e59c89776eaa59790d44b3edd14277435225ab08b6e7603763101b89de83d935

case "$(uname -m)" in
  x86_64|amd64)  ARCH=x64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "WPRack: this processor ($(uname -m)) is not supported (x86_64 or arm64 only)." >&2; exit 1 ;;
esac

# ---- PowerShell 7 ------------------------------------------------------------
PWSH=$(command -v pwsh 2>/dev/null)
if [ -z "$PWSH" ]; then
  PWSH="$BASE/runtime/pwsh/pwsh"
  if [ ! -x "$PWSH" ]; then
    echo
    echo " WPRack's Control Panel runs on PowerShell 7, which is not installed."
    echo " Getting it once into $BASE/runtime/pwsh (about 75 MB)..."
    echo
    command -v curl >/dev/null 2>&1 || { echo " curl is needed for this. Install curl, or PowerShell 7 (pwsh), then run this again." >&2; exit 1; }
    file="powershell-$PWSH_VERSION-linux-$ARCH.tar.gz"
    tmp="$BASE/runtime/_$file"
    mkdir -p "$BASE/runtime"
    curl -fL --progress-bar -o "$tmp" "https://github.com/PowerShell/PowerShell/releases/download/v$PWSH_VERSION/$file" || { rm -f "$tmp"; echo " Download failed." >&2; exit 1; }
    eval want=\$PWSH_SHA_$ARCH
    have=$(sha256sum "$tmp" | cut -d' ' -f1)
    if [ "$have" != "$want" ]; then rm -f "$tmp"; echo " The download is corrupt (checksum mismatch). Run this again." >&2; exit 1; fi
    rm -rf "$BASE/runtime/pwsh" && mkdir -p "$BASE/runtime/pwsh"
    tar -xzf "$tmp" -C "$BASE/runtime/pwsh" && rm -f "$tmp" && chmod +x "$PWSH"
    "$PWSH" -NoProfile -Command 'exit 0' || { echo " PowerShell 7 does not run here (it needs libicu: install your distro's icu package)." >&2; exit 1; }
    echo " PowerShell $PWSH_VERSION ready."
  fi
fi
export WPRACK_PWSH="$PWSH"

# ---- Electron ------------------------------------------------------------------
if [ ! -x "$BASE/electron/wprack" ]; then
  echo
  echo " The Control Panel window (portable Electron) is not in this stack yet."
  echo " Getting it once into $BASE/electron/"
  echo
  "$PWSH" -NoProfile -File "$BASE/scripts/helper/get-electron.ps1" -Console
fi

if [ -x "$BASE/electron/wprack" ]; then
  # Chromium's sandbox helper must be owned by root with the setuid bit; a
  # portable copy isn't, and some distros also block the user-namespace sandbox.
  # The window only shows this stack's own local dashboard, so it then runs without.
  sandbox=--no-sandbox
  sb="$BASE/electron/chrome-sandbox"
  if [ -u "$sb" ] && [ "$(stat -c %u "$sb" 2>/dev/null)" = 0 ]; then sandbox=; fi
  cd "$BASE/electron" || exit 1
  nohup "$BASE/electron/wprack" $sandbox "$@" >/dev/null 2>&1 &
  exit 0
fi

echo
echo " Could not get Electron - opening the Control Panel in the browser instead."
nohup "$PWSH" -NoProfile -File "$BASE/dashboard/server/server.ps1" >/dev/null 2>&1 &
