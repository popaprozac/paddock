#!/usr/bin/env bash
# Build paddock for Linux with Swift's static Linux SDK: one static binary per architecture, which
# runs on any Linux with no Swift runtime installed. Each goes in
# paddock-<version>-linux-<arch>.tar.gz with paddock's license and the notices of what it's built
# with. Runs on Linux, as in Swift's 6.4.3 container: the package declares the Linux paddock only
# when the manifest is read off macOS. Installs the SDK first if it's missing.
# Usage: scripts/package-linux.sh [aarch64|x86_64]...   (default: both)
# Writes the tarballs in $PACKAGE_DIR (default: .build/package) and prints each one's SHA-256.
set -euo pipefail

sdk=swift-6.4.3-RELEASE_static-linux-0.1.0
sdk_url=https://download.swift.org/swift-6.4.3-release/static-sdk/swift-6.4.3-RELEASE/$sdk.artifactbundle.tar.gz
sdk_checksum=529e6982974de78793c8348c1459105a772f54b464a51edf074e5b9c4bfe7c73  # from swift.org/install/linux
# The SDK carries no license files, so the notices it needs are in scripts/notices: musl's, for
# the musl it's built on; musl-fts's, the fts(3) it adds to musl (resources/fts/VERSION in
# swift-docker's swift-ci/sdks/static-linux); ICU's, for the ICU in its Foundation
# (swift-foundation-icu's uvernum.h at the same Swift release); and, at that Swift release,
# swift-foundation's NOTICE.txt, for the base64 code it derives from others, and the BSD notice of
# CoreFoundation's uuid.c. Change them with the SDK.
swift_version=6.4.3
musl_version=1.2.5
musl_fts_version=1.2.7
icu_version=76.1

[[ "$sdk" == "swift-$swift_version-RELEASE_"* ]] || { echo "error: swift_version isn't the SDK's Swift" >&2; exit 1; }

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

# Which notice a static library the link took code from needs: one of those, or none, for the
# rest of Swift's runtime, Foundation and dispatch (Apache 2.0 with the runtime library exception),
# LLVM's C++ runtime (Apache 2.0 with the LLVM exception) and zlib, whose licenses ask for none in
# a binary. A library this doesn't know stops the script, so a new one can't ship without its notice.
notice_for() {
  case "$(basename "$1")" in
    libc.a|libm.a|libpthread.a|librt.a|libdl.a|libutil.a|libresolv.a|libcrypt.a|libxnet.a) echo musl ;;
    libfts.a) echo musl-fts ;;
    lib_FoundationICU.a) echo icu ;;
    libFoundationEssentials.a|libFoundationInternationalization.a|lib_FoundationCShims.a|lib_FoundationCollections.a)
      echo swift-foundation ;;
    libCoreFoundation.a) echo corefoundation ;;
    libswift*.a|libFoundation.a|libdispatch.a|libBlocksRuntime.a) echo none ;;
    libc++.a|libc++abi.a|libunwind.a|libclang_rt.*.a) echo none ;;
    libz.a) echo none ;;
    *) echo unknown ;;
  esac
}

# The licenses of what the Linux paddock is built with: each package's, but the Mac-only ones,
# for MCP and image files, and the SDK libraries' that ask for one. A text that appears more than
# once, as Apache 2.0 does, goes in once, and its other places point to it.
notices() {  # <the notices the SDK's libraries need>...
  local identity location pin dir file hash need
  local -A seen=()
  include() {  # <file> <its name in the notices>
    hash="$(sha256sum "$1" | cut -d' ' -f1)"
    if [[ -n "${seen[$hash]:-}" ]]; then
      printf '\n---- %s: the same text as %s, above\n' "$2" "${seen[$hash]}"
      return 0
    fi
    seen[$hash]="$2"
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
  for need in "$@"; do
    case "$need" in
      musl)
        printf '\n\n==== musl %s (https://musl.libc.org), the C library, from Swift'"'"'s static Linux SDK\n' "$musl_version"
        include scripts/notices/musl-$musl_version-COPYRIGHT "musl/COPYRIGHT" ;;
      musl-fts)
        printf '\n\n==== musl-fts %s (https://github.com/void-linux/musl-fts), fts(3) from NetBSD, from Swift'"'"'s static Linux SDK\n' "$musl_fts_version"
        include scripts/notices/musl-fts-$musl_fts_version-COPYRIGHT "musl-fts/COPYRIGHT" ;;
      icu)
        printf '\n\n==== ICU %s (https://icu.unicode.org), in Foundation, from Swift'"'"'s static Linux SDK\n' "$icu_version"
        include scripts/notices/icu-$icu_version-LICENSE "icu/LICENSE" ;;
      swift-foundation)
        printf '\n\n==== swift-foundation %s (https://github.com/swiftlang/swift-foundation), from Swift'"'"'s static Linux SDK\n' "$swift_version"
        include scripts/notices/swift-foundation-$swift_version-NOTICE.txt "swift-foundation/NOTICE.txt" ;;
      corefoundation)
        printf '\n\n==== CoreFoundation'"'"'s uuid.c, in swift-corelibs-foundation %s (https://github.com/swiftlang/swift-corelibs-foundation), from Swift'"'"'s static Linux SDK\n' "$swift_version"
        include scripts/notices/corefoundation-$swift_version-uuid-COPYRIGHT "swift-corelibs-foundation/Sources/CoreFoundation/uuid.c" ;;
    esac
  done
}

for arch in "${archs[@]}"; do
  triple="$arch-swift-linux-musl"
  bin="$(swift build -c release --swift-sdk "$triple" --show-bin-path)"
  # lld's record of each archive member the link took and why: what the notices go by.
  linked="$bin/paddock.why-extract"
  swift build -c release --product paddock --swift-sdk "$triple" -Xlinker --strip-all -Xlinker "--why-extract=$linked"
  binary="$bin/paddock"
  if readelf -l "$binary" | grep -q 'program interpreter'; then
    echo "error: $binary isn't static: it asks for a program interpreter" >&2
    exit 1
  fi
  if [[ "$arch" == "$(uname -m)" ]] && [[ "$("$binary" --version)" != "$version" ]]; then
    echo "error: $binary --version doesn't print $version" >&2
    exit 1
  fi

  sdk_root="$(swift sdk configure --show-configuration "$sdk" "$triple" | sed -n 's/^sdkRootPath: //p')"
  if [[ "$sdk_root" != *"/musl-$musl_version.sdk/"* ]]; then
    echo "error: the SDK's musl isn't $musl_version ($sdk_root): update musl_version and its notice" >&2
    exit 1
  fi
  [[ -s "$linked" ]] || { echo "error: no link record at $linked: delete $bin and run this again" >&2; exit 1; }
  needs=() unknown=()
  while read -r library; do
    need="$(notice_for "$library")"
    echo "  linked: ${library#"$sdk_root"/} ($need)" >&2
    case "$need" in
      unknown) unknown+=("$library") ;;
      none) ;;
      *) [[ " ${needs[*]-} " == *" $need "* ]] || needs+=("$need") ;;
    esac
  done < <(awk -F'\t' 'NR > 1 { sub(/\(.*$/, "", $2); print $2 }' "$linked" | sort -u |
             grep -v -e "^$root/.build/" -e '^\.build/')  # the packages' own, whose notices come from their checkouts
  if [[ ${#unknown[@]} -gt 0 ]]; then
    printf 'error: no notice is known for %s: add it to notice_for\n' "${unknown[@]}" >&2
    exit 1
  fi
  [[ " ${needs[*]-} " == *" musl "* ]] || { echo "error: the link record shows no musl, so it can't be read right" >&2; exit 1; }

  name="paddock-$version-linux-$arch"
  rm -rf "${out:?}/$name" "$out/$name.tar.gz"
  mkdir "$out/$name"
  cp "$binary" "$out/$name/paddock"
  cp LICENSE "$out/$name/LICENSE"
  notices "${needs[@]}" > "$out/$name/THIRD-PARTY-NOTICES.txt"
  tar -C "$out" --owner=0 --group=0 --numeric-owner -czf "$out/$name.tar.gz" "$name"
  rm -rf "${out:?}/$name"
  echo "$(sha256sum "$out/$name.tar.gz" | cut -d' ' -f1)  $out/$name.tar.gz ($(du -h "$out/$name.tar.gz" | cut -f1))"
done
