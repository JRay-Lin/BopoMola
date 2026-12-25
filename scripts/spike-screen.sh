#!/bin/bash
# SPIKE ghost text and screen context. Adds two things to the development build: 善解灰字.xpc inside the app, which writes the ghost text
# with the model in data/ghost/ghost-1.7b-v3 (docs/spec/models.md), and 善解讀畫面.app, which reads the window being typed into from outside the sandbox.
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
GID=$ID.ghost GHOST="$APP/Contents/XPCServices/善解灰字.xpc" MODEL=data/ghost/ghost-1.7b-v3 KERNELS=build/mlx.metallib

info() { local p="$1" kv; shift; plutil -create xml1 "$p"; for kv in "$@"; do plutil -insert "${kv%%=*}" -string "${kv#*=}" "$p"; done; }

check_model() {
  awk -F'\t' -v d="$MODEL" '{ print $3 "  " d "/" $1 }' data/ghost-model.tsv | shasum -a 256 -c - >/dev/null 2>&1 \
    || fail "$MODEL is not the model of data/ghost-model.tsv; put these files there: $(cut -f1 data/ghost-model.tsv | tr '\n' ' ')"
}

# `swift build` does not compile .metal files. MLX loads these kernels from one library and has the system compile the others when used.
build_kernels() {
  local src=macos/GhostModel/.build/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal t f
  [ "$KERNELS" -nt macos/GhostModel/Package.resolved ] && return
  xcrun -f metal >/dev/null 2>&1 || fail "the Metal compiler is missing: xcodebuild -downloadComponent MetalToolchain"
  t="$(mktemp -d)"
  while IFS= read -r f; do
    xcrun -sdk macosx metal -O3 -fno-fast-math -mmacosx-version-min=14.0 -I "$src" -c "$f" -o "$t/$(basename "$f" .metal).air"
  done < <(find "$src" -name '*.metal')
  mkdir -p build; xcrun -sdk macosx metallib "$t"/*.air -o "$KERNELS"
  rm -rf "$t"
}

build_ghost() {  # build_ghost <signing identity>; before the app is signed
  local bin res="$GHOST/Contents/Resources" ent=build/.entitlements-ghost.plist f mlx=macos/GhostModel/.build/checkouts/mlx-swift
  swift build -c release --package-path macos/GhostModel --force-resolved-versions --product GhostService
  bin="$(swift build -c release --package-path macos/GhostModel --force-resolved-versions --show-bin-path)"
  build_kernels
  mkdir -p "$GHOST/Contents/MacOS" "$res/model" "$res/LICENSES"
  cp "$bin/GhostService" "$GHOST/Contents/MacOS/shanjie-ghost"
  cp "$KERNELS" data/ghost-model.tsv "$res/"
  while IFS=$'\t' read -r f _; do cp -c "$MODEL/$f" "$res/model/" 2>/dev/null || cp "$MODEL/$f" "$res/model/"; done < data/ghost-model.tsv
  cp LICENSES/ghost-model.md "$res/LICENSES/"
  cp "$mlx/LICENSE" "$res/LICENSES/mlx-swift-MIT.txt"; cp "$mlx/Source/Cmlx/mlx/LICENSE" "$res/LICENSES/mlx-MIT.txt"
  cp "$mlx/Source/Cmlx/metal-cpp/LICENSE.txt" "$res/LICENSES/metal-cpp-Apache-2.0.txt"
  cp "$mlx/Source/Cmlx/fmt/LICENSE" "$res/LICENSES/fmt-MIT.txt"; cp "$mlx/Source/Cmlx/json/LICENSE.MIT" "$res/LICENSES/json-MIT.txt"
  cp macos/GhostModel/.build/checkouts/swift-numerics/LICENSE.txt "$res/LICENSES/swift-numerics-Apache-2.0.txt"
  info "$GHOST/Contents/Info.plist" CFBundleIdentifier="$GID" CFBundleExecutable=shanjie-ghost CFBundlePackageType=XPC! CFBundleName=善解灰字 \
    CFBundleDisplayName=善解灰字 CFBundleShortVersionString=0.0.1 CFBundleVersion=1 LSMinimumSystemVersion=14.0
  plutil -insert XPCService -json '{"ServiceType":"Application"}' "$GHOST/Contents/Info.plist"
  plutil -create xml1 "$ent"; $PB -c 'Add :com.apple.security.app-sandbox bool true' "$ent"
  codesign --force --options runtime --sign "$1" --entitlements "$ent" "$GHOST"
  plutil -insert ShanjieGhostService -string "$GID" "$APP/Contents/Info.plist"
  plutil -insert ShanjieGhostModel -string "$(basename "$MODEL")" "$APP/Contents/Info.plist"  # for the 關於 page
}

build() {
  local sign team
  sign="$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2; exit}')"
  [ -n "$sign" ] || fail "no Apple Development identity in the keychain"
  check_model
  SHANJIE_TYPING_LOG=1 make bundle
  swift build -c release --package-path macos --force-resolved-versions --product ShanjieScreen
  local bin; bin="$(swift build -c release --package-path macos --force-resolved-versions --show-bin-path)"
  rm -rf "$HELPER"; mkdir -p "$HELPER/Contents/MacOS"
  cp "$bin/ShanjieScreen" "$HELPER/Contents/MacOS/shanjie-screen"
  local p="$HELPER/Contents/Info.plist"
  info "$p" CFBundleIdentifier="$HID" CFBundleExecutable=shanjie-screen CFBundlePackageType=APPL CFBundleName=善解讀畫面 \
    CFBundleDisplayName=善解讀畫面 CFBundleShortVersionString=0.0.1 CFBundleVersion=1 LSMinimumSystemVersion=14.0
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
  build_ghost "$sign"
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
  $PB -c 'Print :ShanjieGhostService' "$APP/Contents/Info.plist" >/dev/null 2>&1 || fail "run '$0 build' first"
  codesign --verify --strict --deep "$APP" || fail "$APP changed after it was signed; run '$0 build' again"  # the model included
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
