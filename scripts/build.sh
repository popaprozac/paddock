#!/usr/bin/env bash
# Build paddock and ad-hoc sign it with the virtualization entitlement, make Paddock.app, the
# menu bar app, beside it, and stage the guest agent's and session helper's files in a 'guest'
# folder there.
# Usage: scripts/build.sh [debug|release]   (default: release)
# Prints the path of the signed binary on success.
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

swift build -c "$config" >&2
bin="$(swift build -c "$config" --show-bin-path)/paddock"

# Virtualization.framework refuses to start VMs without this entitlement.
codesign --force --sign - --entitlements "$root/paddock.entitlements" "$bin" >&2
codesign --verify --strict "$bin"
if ! codesign -d --entitlements - "$bin" 2>/dev/null | grep -q com.apple.security.virtualization; then
  echo "error: entitlement missing from $bin" >&2
  exit 1
fi

# Paddock.app, the menu bar app, from paddock-app: a bundle so macOS treats it as an app, and only
# in the menu bar (LSUIElement). It runs no VMs, so it's signed ad hoc with no entitlements.
app="$(dirname "$bin")/Paddock.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(dirname "$bin")/paddock-app" "$app/Contents/MacOS/Paddock"
version="$("$bin" --version)"
cat > "$app/Contents/Info.plist" <<PLIST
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
plutil -lint "$app/Contents/Info.plist" >&2
codesign --force --sign - "$app" >&2
codesign --verify --strict "$app"
echo "menu bar app: $app" >&2

# paddock-net, each VM's userspace network stack, is Go and sits next to paddock.
if ! command -v go >/dev/null; then
  echo "error: paddock-net needs Go (https://go.dev/dl)" >&2
  exit 1
fi
(cd "$root/paddock-net" && go build -trimpath -o "$(dirname "$bin")/paddock-net" .) >&2
# paddock-control, the control plane, is Go too; it also builds for Linux (GOOS=linux).
(cd "$root/paddock-control" && go build -trimpath -o "$(dirname "$bin")/paddock-control" .) >&2

# In the guest, paddock-session needs Accessibility and paddock-guestd Full Disk Access, which
# macOS grants per signature. Signed with a stable certificate, rebuilt binaries keep the grants;
# signed ad hoc, every build needs them granted again.
identity="${PADDOCK_SIGNING_IDENTITY:-paddock local signing}"
if security find-identity -p codesigning | grep -qF "\"$identity\""; then
  for name in paddock-session paddock-guestd; do
    codesign --force --sign "$identity" "$(dirname "$bin")/$name" >&2
  done
else
  echo "note: no '$identity' code-signing certificate, so paddock-session and paddock-guestd are" \
    "signed ad hoc; grant them Accessibility and Full Disk Access in golden again after every build" >&2
fi

# Stage the guest agent with its launchd job and installer, for 'paddock run --share'.
guest="$(dirname "$bin")/guest"
rm -rf "$guest"
mkdir -p "$guest"
cp "$(dirname "$bin")/paddock-guestd" "$(dirname "$bin")/paddock-session" \
  "$root/guest/paddock.guestd.plist" "$root/guest/paddock.session.plist" "$root/guest/install.sh" "$guest/"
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
echo "guest agent files: $guest" >&2

echo "$bin"
