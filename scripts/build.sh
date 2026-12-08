#!/usr/bin/env bash
# Build Paddock.app: the menu bar app, with paddock (ad-hoc signed with the virtualization
# entitlement), paddock-net and paddock-control in Contents/Helpers and the guest agents' files in
# Contents/Resources/guest. Beside the app it leaves links named paddock, paddock-control and guest
# into it, so paths to the build folder keep working.
# Usage: scripts/build.sh [debug|release]   (default: release)
# Prints the path of the paddock link on success.
set -euo pipefail

config="${1:-release}"
case "$config" in
  debug|release) ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 64 ;;
esac

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "error: paddock needs Apple silicon to run macOS guests" >&2
  exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

out="$(swift build -c "$config" --show-bin-path)"
bin="$out/paddock"
# The link an earlier build left goes first, so swift build links a new file instead of writing
# through it into the app, where a running serve may be using that binary.
if [[ -L "$bin" ]]; then rm -f "$bin"; fi
swift build -c "$config" >&2

# Made in a bundle of its own and swapped in at the end.
app="$out/Paddock.app"
next="$out/Paddock.app.next"
rm -rf "$next"
helpers="$next/Contents/Helpers"
guest="$next/Contents/Resources/guest"
mkdir -p "$next/Contents/MacOS" "$helpers" "$guest"

# Helpers, not MacOS: Paddock and paddock would clash on a case-insensitive disk.
cp "$bin" "$helpers/paddock"
# Virtualization.framework refuses to start VMs without this entitlement.
codesign --force --sign - --entitlements "$root/paddock.entitlements" "$helpers/paddock" >&2
codesign --verify --strict "$helpers/paddock"
if ! codesign -d --entitlements - "$helpers/paddock" 2>/dev/null | grep -q com.apple.security.virtualization; then
  echo "error: entitlement missing from $helpers/paddock" >&2
  exit 1
fi

# paddock-net, each VM's userspace network stack, is Go and sits next to paddock.
if ! command -v go >/dev/null; then
  echo "error: paddock-net needs Go (https://go.dev/dl)" >&2
  exit 1
fi
(cd "$root/paddock-net" && go build -trimpath -o "$helpers/paddock-net" .) >&2
# paddock-control, the control plane, is Go too; it also builds for Linux (GOOS=linux).
(cd "$root/paddock-control" && go build -trimpath -o "$helpers/paddock-control" .) >&2

# In the guest, paddock-session needs Accessibility and paddock-guestd Full Disk Access, which
# macOS grants per signature. Signed with a stable certificate, rebuilt binaries keep the grants;
# signed ad hoc, every build needs them granted again.
cp "$out/paddock-guestd" "$out/paddock-session" \
  "$root/guest/paddock.guestd.plist" "$root/guest/paddock.session.plist" "$root/guest/install.sh" "$guest/"
identity="${PADDOCK_SIGNING_IDENTITY:-paddock local signing}"
if security find-identity -p codesigning | grep -qF "\"$identity\""; then
  for name in paddock-session paddock-guestd; do
    codesign --force --sign "$identity" "$guest/$name" >&2
  done
else
  echo "note: no '$identity' code-signing certificate, so paddock-session and paddock-guestd are" \
    "signed ad hoc; grant them Accessibility and Full Disk Access in golden again after every build" >&2
fi
# The Linux guests' agent is Go as well: static, for arm64 Linux, with its systemd unit.
mkdir -p "$guest/linux"
(cd "$root/paddock-guestd-linux" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 \
  go build -trimpath -ldflags='-s -w' -o "$guest/linux/paddock-guestd" .) >&2
cp "$root/paddock-guestd-linux/paddock-guestd.service" "$guest/linux/"
# The Windows guests' agent too, for Windows on Arm, with its installer.
mkdir -p "$guest/windows"
(cd "$root/paddock-guestd-windows" && GOOS=windows GOARCH=arm64 CGO_ENABLED=0 \
  go build -trimpath -ldflags='-s -w' -o "$guest/windows/paddock-guestd.exe" .) >&2
cp "$root/paddock-guestd-windows/install.ps1" "$guest/windows/"

# The menu bar app itself, from paddock-app: only in the menu bar (LSUIElement). It runs no VMs,
# so it's signed ad hoc with no entitlements, after everything inside it.
cp "$out/paddock-app" "$next/Contents/MacOS/Paddock"
version="$("$helpers/paddock" --version)"
cat > "$next/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.popaprozac.paddock</string>
  <key>CFBundleName</key><string>Paddock</string>
  <key>CFBundleExecutable</key><string>Paddock</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$next/Contents/Info.plist" >&2
codesign --force --sign - "$next" >&2
codesign --verify --strict --deep "$next"

# Swap it in, then link to it from where these files used to be built. A VM or serve running from
# the old bundle keeps running on it.
rm -rf "$app"
mv "$next" "$app"
rm -rf "$out/guest" "$out/paddock-net"
ln -sfn "Paddock.app/Contents/Helpers/paddock" "$bin"
ln -sfn "Paddock.app/Contents/Helpers/paddock-control" "$out/paddock-control"
ln -sfn "Paddock.app/Contents/Resources/guest" "$out/guest"
echo "menu bar app: $app" >&2
echo "guest agent files: $app/Contents/Resources/guest" >&2

echo "$bin"
