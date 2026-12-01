#!/usr/bin/env bash
# Build paddock for Linux with Swift's static Linux SDK: one static binary per architecture, which
# runs on any Linux with no Swift runtime installed. Each goes in
# paddock-<version>-linux-<arch>.tar.gz with paddock's license and its packages' notices.
# Runs on Linux, as in Swift's 6.4.3 container: the package declares the Linux paddock only when
# the manifest is read off macOS. Installs the SDK first if it's missing.
# Usage: scripts/package-linux.sh [aarch64|x86_64]...   (default: both)
# Writes the tarballs in $PACKAGE_DIR (default: .build/package) and prints each one's SHA-256.
set -euo pipefail

sdk=swift-6.4.3-RELEASE_static-linux-0.1.0
sdk_url=https://download.swift.org/swift-6.4.3-release/static-sdk/swift-6.4.3-RELEASE/$sdk.artifactbundle.tar.gz
sdk_checksum=529e6982974de78793c8348c1459105a772f54b464a51edf074e5b9c4bfe7c73  # from swift.org/install/linux

archs=("$@")
[[ ${#archs[@]} -gt 0 ]] || archs=(aarch64 x86_64)
for arch in "${archs[@]}"; do
  case "$arch" in
    aarch64|x86_64) ;;
    *) echo "usage: $0 [aarch64|x86_64]..." >&2; exit 64 ;;
  esac
done

if [[ "$(uname -s)" != Linux ]]; then
  echo "error: run this on Linux: the package declares the Linux paddock only there" >&2
  exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
out="${PACKAGE_DIR:-$root/.build/package}"
mkdir -p "$out"
version="$(sed -n 's/^public let paddockVersion = "\(.*\)"$/\1/p' Sources/PaddockClient/Version.swift)"
[[ -n "$version" ]] || { echo "error: can't read paddockVersion in Sources/PaddockClient/Version.swift" >&2; exit 1; }

swift sdk list | grep -qx "$sdk" || swift sdk install "$sdk_url" --checksum "$sdk_checksum"

# The licenses of what the Linux paddock is built with: each package's, and the SDK's own (musl
# and the rest of its C libraries). The Mac-only packages, for MCP and image files, are left out.
# A text that appears more than once, as the SDK's do in each architecture's part, goes in once.
notices() {
  local bundle="$1" identity location pin dir file hash
  local -A seen=()
  include() {  # <file> <its name in the notices>
    hash="$(sha256sum "$1" | cut -d' ' -f1)"
    [[ -z "${seen[$hash]:-}" ]] || return 0
    seen[$hash]=1
    echo "  notice: $2" >&2
    printf '\n---- %s\n\n' "$2"
    cat "$1"
  }
  echo "paddock $version is built with the software below. Each part's license and notices follow."
  while read -r identity location pin; do
    case "$identity" in yams|swift-sdk|eventsource) continue ;; esac
    dir="$(find .build/checkouts -mindepth 1 -maxdepth 1 -iname "$identity" | head -1)"
    [[ -n "$dir" ]] || { echo "error: no checkout of $identity" >&2; return 1; }
    printf '\n\n==== %s %s (%s)\n' "$identity" "$pin" "$location"
    while read -r file; do
      include "$file" "$identity/${file#"$dir"/}"
    done < <(find "$dir" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'NOTICE*' -o -iname 'COPYING*' \) | sort
             find "$dir/Sources" -type f -iname 'LICENSE*' 2>/dev/null | sort)
  done < <(awk -F'"' '
    function flush() { if (id != "") print id, loc, (ver != "" ? ver : substr(rev, 1, 12)); id = ver = rev = "" }
    /"identity" : "/ { flush(); id = $4 }
    /"location" : "/ { loc = $4 }
    /"revision" : "/ { rev = $4 }
    /"version" : "/  { ver = $4 }
    END { flush() }' Package.resolved)
  printf '\n\n==== The static Linux SDK, %s\n' "$sdk"
  local found=0
  while read -r file; do
    include "$file" "${file#"$bundle"/}"
    found=1
  done < <(find "$bundle" -type f \( -iname 'COPYRIGHT*' -o -iname 'LICENSE*' -o -iname 'NOTICE*' -o -iname 'COPYING*' \) \
             -not -path '*/include/*' | sort)
  # musl's MIT license asks for its notice in every copy, so a bundle without license files stops here.
  [[ $found == 1 ]] || { echo "error: no license files in $bundle" >&2; return 1; }
}

for arch in "${archs[@]}"; do
  triple="$arch-swift-linux-musl"
  swift build -c release --product paddock --swift-sdk "$triple" -Xlinker --strip-all
  binary="$(swift build -c release --swift-sdk "$triple" --show-bin-path)/paddock"
  if readelf -l "$binary" | grep -q 'program interpreter'; then
    echo "error: $binary isn't static: it asks for a program interpreter" >&2
    exit 1
  fi
  if [[ "$arch" == "$(uname -m)" ]] && [[ "$("$binary" --version)" != "$version" ]]; then
    echo "error: $binary --version doesn't print $version" >&2
    exit 1
  fi

  sdk_root="$(swift sdk configure --show-configuration "$sdk" "$triple" | sed -n 's/^sdkRootPath: //p')"
  bundle="${sdk_root%%"$sdk.artifactbundle"*}$sdk.artifactbundle"
  [[ -d "$bundle" ]] || { echo "error: can't find the SDK's bundle from its root, $sdk_root" >&2; exit 1; }

  name="paddock-$version-linux-$arch"
  rm -rf "${out:?}/$name" "$out/$name.tar.gz"
  mkdir "$out/$name"
  cp "$binary" "$out/$name/paddock"
  cp LICENSE "$out/$name/LICENSE"
  notices "$bundle" > "$out/$name/THIRD-PARTY-NOTICES.txt"
  tar -C "$out" --owner=0 --group=0 --numeric-owner -czf "$out/$name.tar.gz" "$name"
  rm -rf "${out:?}/$name"
  echo "$(sha256sum "$out/$name.tar.gz" | cut -d' ' -f1)  $out/$name.tar.gz ($(du -h "$out/$name.tar.gz" | cut -f1))"
done
