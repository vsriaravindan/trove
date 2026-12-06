#!/usr/bin/env bash
# User-level install: no root, no package manager, nothing outside ~/.local.
# Installs the GUI, the `trove` CLI, the desktop entry and the icon, then
# registers a Hyprland keybinding for instant capture if Hyprland is present.
set -euo pipefail
cd "$(dirname "$0")/.."

PREFIX="${PREFIX:-$HOME/.local}"
BIN="$PREFIX/bin"
APPS="$PREFIX/share/applications"
ICONS="$PREFIX/share/icons/hicolor"

if [ ! -x build/linux/x64/release/bundle/trove ]; then
  echo "Build first: flutter build linux --release" >&2
  exit 1
fi

echo "Installing to $PREFIX"
mkdir -p "$BIN" "$APPS" "$ICONS/512x512/apps" "$ICONS/scalable/apps"
rm -rf "$PREFIX/lib/trove"
mkdir -p "$PREFIX/lib/trove"
cp -r build/linux/x64/release/bundle/* "$PREFIX/lib/trove/"
ln -sfn "$PREFIX/lib/trove/trove" "$BIN/trove-gui"

if [ -x build/cli/linux_x64/bundle/bin/trove ]; then
  # Copy the whole CLI bundle (it needs lib/libsqlite3.so next to it), rather
  # than symlinking into the build tree where a `flutter clean` would break it.
  rm -rf "$PREFIX/lib/trove-cli"
  cp -r build/cli/linux_x64/bundle "$PREFIX/lib/trove-cli"
  ln -sfn "$PREFIX/lib/trove-cli/bin/trove" "$BIN/trove"
  echo "  CLI:  $BIN/trove"
else
  echo "  (CLI not built — run: dart build cli)"
fi

cp assets/icon/trove-512.png "$ICONS/512x512/apps/app.trove.png"
cp assets/icon/trove.svg "$ICONS/scalable/apps/app.trove.svg"
sed 's#^Exec=trove#Exec=trove-gui#' packaging/trove.desktop > "$APPS/trove.desktop"
sed -i 's#^Exec=trove capture#Exec=trove-gui --capture#' "$APPS/trove.desktop"
update-desktop-database "$APPS" 2>/dev/null || true
update-mime-database "$PREFIX/share/mime" 2>/dev/null || true
gtk-update-icon-cache -f -t "$ICONS" 2>/dev/null || true

echo "  GUI:  $BIN/trove-gui"
echo "  menu: $APPS/trove.desktop"

# Hyprland (Omarchy configures Hyprland in Lua, see ~/.config/hypr/bindings.lua).
cat <<'HINT'

Optional: add these two lines to ~/.config/hypr/bindings.lua, then
`hyprctl reload && hyprctl configerrors`.

  o.bind("SUPER + SHIFT + V", "Trove", { launch = "trove-gui" })
  o.bind("SUPER + SHIFT + T", "Trove quick capture", "trove capture")
HINT
