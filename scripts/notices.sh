# Sourced by scripts/package-linux.sh and scripts/package-windows.sh: the THIRD-PARTY-NOTICES.txt
# each package carries, and the versions of the texts in scripts/notices it draws on. Swift's
# runtimes carry no license files, so those texts are kept here: musl's, for the musl Swift's
# static Linux SDK is built on; musl-fts's, the fts(3) that SDK adds to musl (resources/fts/VERSION
# in swift-docker's swift-ci/sdks/static-linux); ICU's, for the ICU in Foundation
# (swift-foundation-icu's uvernum.h at the same Swift release); and, at that Swift release,
# swift-foundation's NOTICE.txt, for the base64 code it derives from others, and the BSD notice of
# CoreFoundation's uuid.c. Change them with Swift. Needs bash 4, and $version set to paddock's.
swift_version=6.4.3
musl_version=1.2.5
musl_fts_version=1.2.7
icu_version=76.1

# The licenses of what paddock is built with: each package's, but the Mac-only ones, for MCP and
# image files, and those of the runtime's parts that ask for one. A text that appears more than
# once, as Apache 2.0 does, goes in once, and its other places point to it.
notices() {  # <where the runtime comes from> <the notices its parts need>...
  local from="$1" identity location pin dir file hash need
  shift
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
        printf '\n\n==== musl %s (https://musl.libc.org), the C library, from %s\n' "$musl_version" "$from"
        include scripts/notices/musl-$musl_version-COPYRIGHT "musl/COPYRIGHT" ;;
      musl-fts)
        printf '\n\n==== musl-fts %s (https://github.com/void-linux/musl-fts), fts(3) from NetBSD, from %s\n' "$musl_fts_version" "$from"
        include scripts/notices/musl-fts-$musl_fts_version-COPYRIGHT "musl-fts/COPYRIGHT" ;;
      icu)
        printf '\n\n==== ICU %s (https://icu.unicode.org), in Foundation, from %s\n' "$icu_version" "$from"
        include scripts/notices/icu-$icu_version-LICENSE "icu/LICENSE" ;;
      swift-foundation)
        printf '\n\n==== swift-foundation %s (https://github.com/swiftlang/swift-foundation), from %s\n' "$swift_version" "$from"
        include scripts/notices/swift-foundation-$swift_version-NOTICE.txt "swift-foundation/NOTICE.txt" ;;
      corefoundation)
        printf '\n\n==== CoreFoundation'"'"'s uuid.c, in swift-corelibs-foundation %s (https://github.com/swiftlang/swift-corelibs-foundation), from %s\n' "$swift_version" "$from"
        include scripts/notices/corefoundation-$swift_version-uuid-COPYRIGHT "swift-corelibs-foundation/Sources/CoreFoundation/uuid.c" ;;
      *) echo "error: no notice text for $need" >&2; return 1 ;;
    esac
  done
}
