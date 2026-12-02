#!/usr/bin/env bash
# Build paddock for Windows and pack it as paddock-<version>-windows-<arch>.zip: paddock.exe and
# every DLL it needs that Windows doesn't have, Swift's runtime and Microsoft's C++ runtime among
# them, so it runs with nothing installed, with paddock's license and the notices of what it's
# built with (see scripts/notices.sh). Runs in Git Bash on Windows, for this machine's
# architecture, with Visual Studio's tools set up (vcvarsall), as CI's client-windows job does:
# dumpbin lists each file's DLLs, and the C++ runtime comes from $VCToolsRedistDir.
# Usage: scripts/package-windows.sh
# Writes the zip in $PACKAGE_DIR (default: .build/package) and prints its SHA-256.
set -euo pipefail

case "$(uname -s)" in
  MINGW*|MSYS*) ;;
  *) echo "error: run this in Git Bash on Windows" >&2; exit 1 ;;
esac
# Git's own tools before Windows's find.exe and sort.exe, which a bare bash's PATH can put first.
PATH="/usr/bin:$PATH"
for tool in dumpbin cygpath; do
  command -v "$tool" >/dev/null || { echo "error: no $tool: run this with Visual Studio's tools set up (vcvarsall)" >&2; exit 1; }
done
[[ -n "${VCToolsRedistDir:-}" ]] || { echo "error: VCToolsRedistDir isn't set: run this with Visual Studio's tools set up (vcvarsall)" >&2; exit 1; }

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
out="${PACKAGE_DIR:-$root/.build/package}"
mkdir -p "$out"
version="$(sed -n 's/^public let paddockVersion = "\(.*\)"$/\1/p' Sources/PaddockClient/Version.swift)"
[[ -n "$version" ]] || { echo "error: can't read paddockVersion in Sources/PaddockClient/Version.swift" >&2; exit 1; }
source "$root/scripts/notices.sh"

# shortcut: SwiftPM's native build system, as CI's client-windows job uses, so the toolset is
# vcvarsall's Visual Studio 2022; drop it with CI's once Swift's Clang is 22 or newer.
swift build -c release --build-system native --product paddock
binary="$(swift build -c release --build-system native --show-bin-path)/paddock.exe"

machine="$(dumpbin -nologo -headers "$binary" | tr -d '\r' | sed -n 's/^ *[0-9A-F]* machine (\(.*\))$/\1/p' | head -1)"
case "$machine" in
  ARM64) arch=arm64 ;;
  x64) arch=x64 ;;
  *) echo "error: $binary is for '$machine', not ARM64 or x64" >&2; exit 1 ;;
esac
crt="$(cygpath -u "$VCToolsRedistDir")/$arch"
crt="$(find "$crt" -maxdepth 1 -type d -name 'Microsoft.VC*.CRT' | sort | tail -1)"
[[ -d "$crt" ]] || { echo "error: no Microsoft.VC*.CRT folder for $arch in $VCToolsRedistDir" >&2; exit 1; }
windows="$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")"
# Swift's redistributable runtime, not the toolchain's own copies, which PATH can list first.
runtime=""
IFS=: read -ra folders <<< "$PATH"
for folder in "${folders[@]}"; do
  [[ "$folder" == */Programs/Swift/Runtimes/"$swift_version"/usr/bin ]] && { runtime="$folder"; break; }
done
[[ -n "$runtime" ]] || { echo "error: no Swift $swift_version runtime folder in PATH (…/Programs/Swift/Runtimes/$swift_version/usr/bin)" >&2; exit 1; }

# Which notice a DLL in the zip needs, as a whole DLL ships: one of scripts/notices.sh's, or none,
# for the rest of Swift's runtime, Foundation and dispatch (Apache 2.0 with the runtime library
# exception) and Microsoft's C++ runtime (Visual Studio's redistributable code). A DLL this doesn't
# know stops the script, so a new one can't ship without its notice.
notice_for() {
  case "$(basename "$1" | tr '[:upper:]' '[:lower:]')" in
    _foundationicu.dll) echo icu ;;
    foundationessentials.dll|foundationinternationalization.dll|_foundationcshims.dll|_foundationcollections.dll)
      echo swift-foundation ;;
    foundation.dll) echo corefoundation ;;  # CoreFoundation is linked into it
    swift*.dll|dispatch.dll|blocksruntime.dll) echo none ;;
    vcruntime140*.dll|msvcp140*.dll|concrt140.dll|vccorlib140.dll) echo none ;;
    *) echo unknown ;;
  esac
}

# Where a DLL that a file names comes from: the C++ runtime from Visual Studio's redistributable
# folder, as the copies in System32 aren't the ones to ship; Swift's from its runtime folder;
# Windows's own, in its folders or named as an API set, stay out; anything else from the first
# folder in PATH that has it, as Windows looks, which stops the script below.
locate() {  # <DLL name> -> its path, "windows", or nothing
  local name="$1" lower folder
  lower="$(echo "$name" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    vcruntime140*.dll|msvcp140*.dll|concrt140.dll|vccorlib140.dll)
      [[ -f "$crt/$lower" ]] && echo "$crt/$lower"
      return 0 ;;
    api-ms-win-*|ext-ms-*) echo windows; return 0 ;;
  esac
  [[ -f "$runtime/$name" ]] && { echo "$runtime/$name"; return 0; }
  [[ -f "$windows/System32/$name" || -f "$windows/$name" ]] && { echo windows; return 0; }
  for folder in "${folders[@]}"; do
    [[ -f "$folder/$name" ]] && { echo "$folder/$name"; return 0; }
  done
}

name="paddock-$version-windows-$arch"
stage="$out/$name"
rm -rf "${stage:?}" "$out/$name.zip"
mkdir "$stage"
cp "$binary" "$stage/paddock.exe"

# Each file in the zip, from paddock.exe on, and the DLLs it names that Windows doesn't have.
needs=() unknown=() missing=()
queue=("$stage/paddock.exe")
declare -A taken=([paddock.exe]=1)
while [[ ${#queue[@]} -gt 0 ]]; do
  file="${queue[0]}"
  queue=("${queue[@]:1}")
  while read -r dll; do
    key="$(echo "$dll" | tr '[:upper:]' '[:lower:]')"
    [[ -z "${taken[$key]:-}" ]] || continue
    taken[$key]=1
    from="$(locate "$dll")"
    if [[ "$from" == windows ]]; then
      continue
    elif [[ -z "$from" ]]; then
      missing+=("$dll, which $(basename "$file") needs")
      continue
    elif [[ "$from" != "$crt/"* && "$from" != "$runtime/"* ]]; then
      unknown+=("$dll from $from")
      continue
    fi
    need="$(notice_for "$dll")"
    echo "  zip: $dll from ${from%/*} ($need)" >&2
    case "$need" in
      unknown) unknown+=("$dll from $from"); continue ;;
      none) ;;
      *) [[ " ${needs[*]-} " == *" $need "* ]] || needs+=("$need") ;;
    esac
    cp "$from" "$stage/$dll"
    queue+=("$stage/$dll")
  done < <(dumpbin -nologo -dependents "$file" | tr -d '\r' | sed -n 's/^    \([^ ].*\.[dD][lL][lL]\)$/\1/p')
done
if [[ ${#missing[@]} -gt 0 || ${#unknown[@]} -gt 0 ]]; then
  [[ ${#missing[@]} -eq 0 ]] || printf 'error: can'"'"'t find %s\n' "${missing[@]}" >&2
  [[ ${#unknown[@]} -eq 0 ]] || printf 'error: no notice is known for %s: add it to notice_for\n' "${unknown[@]}" >&2
  exit 1
fi

# With PATH cut to Windows's own folders, paddock.exe runs only if the zip has every DLL it needs.
ran="$(PATH="$windows/System32:$windows" "$stage/paddock.exe" --version | tr -d '\r')" || true
[[ "$ran" == "$version" ]] || { echo "error: paddock.exe from the zip's folder alone doesn't print $version: a DLL is missing" >&2; exit 1; }

cp LICENSE "$stage/LICENSE.txt"
notices "Swift's Windows runtime" "${needs[@]}" > "$stage/THIRD-PARTY-NOTICES.txt"
# Windows's own tar writes a zip, which Explorer and Expand-Archive open; Git's tar can't.
"$windows/System32/tar.exe" -a -c -f "$(cygpath -w "$out/$name.zip")" -C "$(cygpath -w "$out")" "$name"
rm -rf "${stage:?}"
echo "$(sha256sum "$out/$name.zip" | cut -d' ' -f1)  $out/$name.zip ($(du -h "$out/$name.zip" | cut -f1))"
