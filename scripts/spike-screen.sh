#!/bin/bash
# SPIKE screen context (throwaway). 善解讀畫面.app reads the window being typed into, outside the sandbox, for the ghost text.
#   scripts/spike-screen.sh build    make bundle, then sign it and the helper with this Mac's Apple Development identity
#   scripts/spike-screen.sh install  run by the user: installs both, starts the helper's launchd service (the permissions: 善解設定, 外觀)
#   scripts/spike-screen.sh remove   run by the user: stops and deletes the helper (the input method stays)
# Unlike build-app.sh this uses the keychain: a permission granted to an ad-hoc signature is lost on every build.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "error: $*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || fail "do not run this as root"
ID=com.nyanako.inputmethod.shanjie.dev HID=$ID.screen
APP="build/善解（開發版）.app" HELPER="build/善解讀畫面.app"
DEST="$HOME/Applications/善解讀畫面.app" AGENT="$HOME/Library/LaunchAgents/$HID.plist" DOMAIN="gui/$(id -u)"
PB=/usr/libexec/PlistBuddy

build() {
  local sign team
  sign="$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2; exit}')"
  [ -n "$sign" ] || fail "no Apple Development identity in the keychain"
  make bundle
  swift build -c release --package-path macos --force-resolved-versions --product ShanjieScreen
  local bin; bin="$(swift build -c release --package-path macos --force-resolved-versions --show-bin-path)"
  rm -rf "$HELPER"; mkdir -p "$HELPER/Contents/MacOS"
  cp "$bin/ShanjieScreen" "$HELPER/Contents/MacOS/shanjie-screen"
  local p="$HELPER/Contents/Info.plist"
  plutil -create xml1 "$p"
  for kv in CFBundleIdentifier="$HID" CFBundleExecutable=shanjie-screen CFBundlePackageType=APPL CFBundleName=善解讀畫面 \
            CFBundleDisplayName=善解讀畫面 CFBundleShortVersionString=0.0.1 CFBundleVersion=1 LSMinimumSystemVersion=14.0; do
    plutil -insert "${kv%%=*}" -string "${kv#*=}" "$p"
  done
  plutil -insert LSUIElement -bool true "$p"
  codesign --force --sign "$sign" "$HELPER"
  team="$(codesign -dvv "$HELPER" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
  [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || fail "the signature has no team"
  peer() { echo "anchor apple generic and identifier \"$1\" and certificate leaf[subject.OU] = \"$team\""; }
  plutil -insert ShanjieScreenService -string "$HID" "$p"
  plutil -insert ShanjieScreenPeer -string "$(peer "$ID")" "$p"
  codesign --force --options runtime --sign "$sign" "$HELPER"

  p="$APP/Contents/Info.plist"
  [ "$($PB -c 'Print :CFBundleIdentifier' "$p")" = "$ID" ] || fail "$APP is not the development build"
  plutil -insert ShanjieScreenService -string "$HID" "$p"
  plutil -insert ShanjieScreenPeer -string "$(peer "$HID")" "$p"
  local ent="build/.entitlements-spike.plist"
  cp "build/.entitlements-$ID.plist" "$ent"
  $PB -c 'Add :com.apple.security.temporary-exception.mach-lookup.global-name array' \
      -c "Add :com.apple.security.temporary-exception.mach-lookup.global-name:0 string $HID" "$ent"
  codesign --force --sign "$sign" --entitlements "$ent" "$APP"
  codesign --verify --strict --deep "$APP"; codesign --verify --strict "$HELPER"
  echo "built $APP and $HELPER"
}

stop() { launchctl bootout "$DOMAIN/$HID" 2>/dev/null || true; }

install() {
  codesign --verify --strict "$HELPER" || fail "run '$0 build' first"
  $PB -c 'Print :ShanjieScreenService' "$APP/Contents/Info.plist" >/dev/null 2>&1 || fail "run '$0 build' first"
  stop
  mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
  rm -rf "$DEST"; ditto "$HELPER" "$DEST"
  rm -f "$AGENT"; plutil -create xml1 "$AGENT"
  plutil -insert Label -string "$HID" "$AGENT"
  plutil -insert ProgramArguments -json '[]' "$AGENT"
  plutil -insert ProgramArguments.0 -string "$DEST/Contents/MacOS/shanjie-screen" "$AGENT"
  plutil -insert ProgramArguments.1 -string --service "$AGENT"
  plutil -insert MachServices -json "{}" "$AGENT"
  $PB -c "Add :MachServices:$HID bool true" "$AGENT"
  plutil -insert ProcessType -string Interactive "$AGENT"
  launchctl bootstrap "$DOMAIN" "$AGENT"
  scripts/install-ime.sh "$APP"
  echo
  echo "請到善解設定的「外觀 → 依畫面內容推薦」允許兩項權限。"
}

remove() { stop; rm -f "$AGENT"; rm -rf "$DEST"; echo "removed the helper"; }

case "${1:-}" in build|install|remove) "$1" ;; *) fail "usage: $0 build|install|remove" ;; esac
