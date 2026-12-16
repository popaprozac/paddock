# Building and testing

## Requirements

- An Apple silicon Mac running macOS 14 or later.
- Swift 6 from Xcode or the Command Line Tools.
- Go, for `paddock-net`, `paddock-control` and the Linux and Windows guest agents. `paddock-net`'s dependencies need Go 1.26; with an older Go installed, Go fetches
  1.26 itself on the first build.
- Disk space for one restore image (about 26 GB for macOS 27) plus the golden VM's disk. The disk
  is sparse, so a fresh install takes about 25 GB of its nominal 80 GB. Delete the cached image
  in `~/.paddock/cache/ipsw` once installed if space is tight; `install` downloads it again.

## Build

```bash
scripts/build.sh
```

The script builds a release build and puts all of it in `Paddock.app`, in the build folder
(`.build/out/Products/Release`):

| In `Paddock.app/Contents` | What it is |
|---|---|
| `MacOS/Paddock` | The menu bar app |
| `Helpers/paddock` | The CLI, signed ad hoc with the `com.apple.security.virtualization` entitlement from `paddock.entitlements` |
| `Helpers/paddock-net` | Each VM's userspace network stack |
| `Helpers/paddock-control` | The control plane |
| `Resources/guest` | The guest agents' files, which `build` installs in images |

Virtualization.framework refuses to start VMs from an unsigned binary, so the script checks the
entitlement and the whole bundle's signature. The CLI and the control plane go in `Helpers`, not
`MacOS`, since `Paddock` and `paddock` would clash on a disk that ignores case. Beside the app it
leaves links named `paddock`, `paddock-control` and `guest` into it, so a path into the build
folder, as in a LaunchAgent, on `PATH` or in `run --share`, keeps working, and it prints the
`paddock` link's path. paddock finds `paddock-net` beside itself and the guest files in its
bundle's `Resources`, following the link. The bundle is made beside the old one and swapped in,
so a `serve` running from the old one keeps running on it until it's restarted. Pass `debug` for
a debug build, in `.build/out/Products/Debug`. Run the tests with `swift test`.

The executables share three Swift libraries. `PaddockClient` holds what crosses the wire and the
client's side of the pool link: serve's requests and answers, the control plane's messages,
tokens and saved identities, enrolling, and the link itself. It also holds how the CLI and the
menu bar app reach serve: `ServeClient`, through the pool or, on a Mac, to its own serve's
socket, and `StatusWatcher` for what `top` and the app show; and what the client commands work
out before sending, such as `KeyInput`'s key codes, macOS's virtual key codes written as numbers,
and `GuestCopy`'s commands in the guest. It builds off Apple too, for the
Linux and Windows client, with swift-crypto there in place of CryptoKit. The link trusts only
the pool's CA, which each OS does its own way, so `ControlTransport` has one implementation per
OS behind `LinkSocket`: URLSession with `PinnedTrust` on macOS; SwiftNIO on Linux, where
URLSession can't trust a private CA; and WinHTTP on Windows, where SwiftNIO doesn't build, with
WinHTTP's own checks off and the certificate checked against a chain engine whose only root is
the pool's CA. On Windows the saved identity's folder and files take the user profile's
permissions (the user, SYSTEM and Administrators), since POSIX modes don't apply there, and a
saved identity, a `get`'s file, a screenshot or a task's bundle is written plainly to a temporary
file that `MoveFileEx` puts in place, since Foundation's atomic write failed there now and then in
CI.
`PaddockCommands` holds the CLI's commands that use serve's pool: `acquire`, `exec`, `task`, `cp`,
`screenshot`, `axtree`, the input commands, `release`, `renew`, `login`, `logout`, `hosts` and
`top`. The Mac's `paddock` adds its own commands to them; off macOS, the `paddock-client` target
makes a `paddock` with those alone. Off macOS the package declares only `PaddockClient`,
`PaddockCommands`, that `paddock` and the client's tests, so `swift build` and `swift test` there
build those alone. `PaddockCore` holds the rest: the VMs and serve's machinery. It re-exports
`PaddockClient`. Keep code that a client needs, and that runs anywhere, in `PaddockClient`, and a
command that runs anywhere in `PaddockCommands`.

`PoolLinkTests` log in to a real control plane, and run when `PADDOCK_CONTROL` names a
`paddock-control` binary: they start it on 127.0.0.1 in a folder in `/tmp`, log in with a login
token, ask for the hosts, and check the refusals, of a token that pins another CA (before its
secret goes out), of another control plane's certificate and, off macOS, of a certificate that
doesn't list the address. Without it they're skipped. `CommandLineTests` run the built `paddock`
against one too, when `PADDOCK_BINARY` names it as well, each with a paddock home of its own: they
log in, list the hosts, run `top --json` and log out, check that a login with a token pinning
another CA fails and saves nothing, and that a VM command with no login goes to this machine's
serve, which off macOS says serve runs only on a Mac. `LoginAgentTests.drivesARealAgent` loads
a throwaway LaunchAgent running `sleep` in this user's login session, and starts, restarts, moves
and stops it, so it runs only with `PADDOCK_LAUNCHD_TESTS=1`.

```bash
(cd paddock-control && go build -o /tmp/paddock-control .)
swift build
PADDOCK_CONTROL=/tmp/paddock-control PADDOCK_BINARY="$(swift build --show-bin-path)/paddock" swift test
```

The app itself is the `paddock-app` executable with an Info.plist (bundle ID
`io.github.popaprozac.paddock`, the version that `paddock --version` prints, menu bar only),
signed ad hoc with no entitlements, since it runs no VMs. Open it with `open`. Its paddock home is
`PADDOCK_HOME` when that is in its environment, as when it's run from a shell, else the folder
chosen in its menu (the `home` default in its domain), else `~/.paddock`; it sets `PADDOCK_HOME`
from the setting as it starts, before anything reads it, for itself and for what it runs. It
shows this Mac's serve, the LaunchAgents of `serve` and the control plane (`LoginAgent` in
PaddockCore, from their plists and `launchctl print`) and, when this Mac is logged in to a control
plane, the pool, read every 2 s while its menu is open and not at all while it's closed. Which VMs
it lists as yours is `HeldVM.list` in PaddockClient: a pool slot the control plane marks `yours`
for the client asking, and a slot of this Mac's that `serve` marks as not from the pool (`pool`).
Its acquire, view, release and logout run the paddock in `Contents/Helpers` (`Helper`); login
runs in the app, so the token stays out of process arguments. Offer, join and leave are
`ServeRequest`s the app sends over serve's socket, as the CLI does, shown from the `offering`,
`control` and `linked` that serve's status carries; `LoginAgent.setControl` keeps `--control` in
serve's plist in step, and it and Edit touch the plist only when `LoginAgent.runs(on:)` the app's
home, as a plist on another home is another serve's. Set Up serve and Edit (`ServeSetup.swift`) write the plist with
`LoginAgent.create` and `setArguments`, reading and rewriting serve's images, `--slots` and
`--memory` with `LoginAgent.ServeSetup`, and list images with `BundleName.images`. With `PADDOCK_APP_SNAPSHOT=<png>` it
reads once, draws the menu into that PNG and exits, to check it without clicking the menu bar.

The script also builds `paddock-net`, each VM's userspace network stack,
when `bench` or `serve` runs with `--userspace` (see [The userspace network](network.md)).
It is Go, on [gvisor-tap-vsock](https://github.com/containers/gvisor-tap-vsock), with its module
in `paddock-net/`. Run its checks with `go vet ./...` and `go test ./...` there.

It builds `paddock-control` as well: the control plane, which knows every Mac in a pool
(see [A pool of Macs](control-plane.md)). It is Go too, with its module in
`paddock-control/`, and builds for Linux with `GOOS=linux go build`. Run its checks the same way.

Last, it builds the guest agent for Linux guests, `paddock-guestd` from `paddock-guestd-linux/`:
Go, built static for arm64 Linux. Its dependencies are godbus (`github.com/godbus/dbus/v5`),
for AT-SPI's D-Bus, and `golang.org/x/sys`, which godbus needs. It goes in the `guest` folder's
`linux` folder with its systemd unit (see [Linux guests](guest-agent.md#linux-guests)). Its tests
run on the Mac with `go test ./...` there, and `GOOS=linux go vet ./...` checks the Linux-only
vsock code.

It builds the guest agent for Windows guests too, `paddock-guestd.exe` from
`paddock-guestd-windows/`: Go, for Windows on Arm, with `golang.org/x/sys` as its only dependency.
It goes in the `guest` folder's `windows` folder with `install.ps1`, which installs it as a
Windows service (see [Windows guests](guest-agent.md#windows-guests)). Its tests run on the Mac
with `go test ./...` there, and `GOOS=windows go vet ./...` checks the Windows-only code.

## Packages

`scripts/package-linux.sh` builds the Linux `paddock` with Swift's static Linux SDK, for
`aarch64`, `x86_64` or both: a static binary, linked with musl, that runs on any Linux with no
Swift runtime installed. It runs on Linux, as in Swift's 6.4.3 container, since the package
declares the Linux `paddock` only when the manifest is read off macOS, and installs the SDK first
if it's missing, checked against the checksum swift.org publishes. Each binary goes in
`paddock-<version>-linux-<arch>.tar.gz`, in `.build/package` or `PACKAGE_DIR`, with paddock's
license and `THIRD-PARTY-NOTICES.txt`. The link writes lld's record of what it took from each
static library (`--why-extract`, beside the binary), and the script sorts each library by the
notice it needs (see below). It also checks that the binary asks for no program interpreter and,
built for this machine's architecture, that it prints its version, and prints each tarball's
SHA-256.

```bash
scripts/package-linux.sh            # both architectures
scripts/package-linux.sh aarch64    # one
```

`scripts/package-windows.sh` builds the Windows `paddock` for this machine's architecture and
packs it as `paddock-<version>-windows-<arch>.zip`, `arm64` or `x64`, in the same folder:
`paddock.exe` and every DLL it needs that Windows doesn't have, so it runs with nothing installed,
with `LICENSE.txt` and `THIRD-PARTY-NOTICES.txt`. It runs in Git Bash, with Visual Studio's tools
set up by `vcvarsall` and Swift on `PATH`, as CI's Windows job has them, and builds with SwiftPM's
native build system, as that job does. It follows each file's DLLs with `dumpbin /dependents`,
from `paddock.exe` on: Swift's come from its runtime folder for the Swift version in
`scripts/notices.sh`, and Microsoft's C++ runtime (`vcruntime140.dll`, `msvcp140.dll` and the
like) from Visual Studio's redistributable folder, `VCToolsRedistDir`, as Microsoft allows; it
leaves out Windows's own and stops on a DLL it can't find or that comes from anywhere else. Each
DLL ships whole, so the script sorts the DLLs, not what was linked, by the notice they need. Then
it runs `paddock.exe --version` with `PATH` cut to Windows's own folders, which fails if the zip
lacks a DLL, and prints the zip's SHA-256. Windows's own `tar.exe` writes the zip.

Both scripts write the notices with `scripts/notices.sh`: the license and notice files of each
package paddock is built with, the Mac-only ones left out, and the notices of the runtime's parts
that ask for one. Swift's runtimes carry no license files, so those are in `scripts/notices`:
musl's; musl-fts's, the fts(3) the static SDK adds to musl; ICU's, the ICU in Foundation;
swift-foundation's `NOTICE.txt`, for the base64 code it derives from others; and the BSD notice of
CoreFoundation's `uuid.c`. The rest of Swift's runtime, Foundation and dispatch (Apache 2.0 with
the runtime library exception), LLVM's C++ runtime, zlib and Microsoft's C++ runtime ask for none
in a binary. A library or DLL a script doesn't know stops it, all of them named, so a new one in a
later Swift can't ship without its notice.

`scripts/notices.sh` names the Swift, musl, musl-fts and ICU versions its texts are for, and
`scripts/package-linux.sh` the static SDK's name, URL and checksum. Change them together, from
swift.org's install page, with the Swift version CI uses, and take the Swift ones' texts again at
the new release. The scripts check the SDK's and the Windows runtime's Swift version and the SDK's
musl; musl-fts's is in swift-docker's `swift-ci/sdks/static-linux/resources/fts/VERSION`, and
ICU's in swift-foundation-icu's `uvernum.h` at the same Swift release.

## Continuous integration

`.github/workflows/ci.yml` runs on every pull request and every push to `main`:

- `swift build` and `swift test` on GitHub's `xcode-27` runner, since paddock uses macOS 27's
  SDK, with `PADDOCK_CONTROL` set to a `paddock-control` the job builds and `PADDOCK_BINARY` to
  the `paddock` it built. SwiftPM clones the
  dependencies from GitHub with the job's read-only token, since GitHub sometimes refuses
  anonymous clones.
- The same on Linux, in Swift's 6.4.3 container on GitHub's `ubuntu-24.04-arm` runner, which
  builds and tests `PaddockClient`, `PaddockCommands` and the client's `paddock`, on SwiftNIO;
  SwiftPM warns there that Yams, which only
  macOS's targets use, isn't used.
- `scripts/package-linux.sh` for each architecture, in the same container on `ubuntu-24.04-arm`
  and `ubuntu-24.04`, then the command-line tests against the packaged binary. Each run keeps both
  tarballs as artifacts.
- The same on Windows, on WinHTTP, for each architecture: `arm64` on GitHub's `windows-11-arm`
  runner and `x64` on `windows-2025`. No setup action installs Swift on Windows on Arm, so the job
  installs it each run, on both: Visual Studio 2022's C++ tools and Windows SDK, which it uses
  through `vcvarsall`, since the Arm image's Visual Studio 2026 has a C++ library that wants a
  newer Clang than Swift 6.4's, then Swift 6.4.3 from swift.org. It checks each installer is signed
  by Microsoft or Apple first. It builds with SwiftPM's native build system, which leaves the
  toolset to Clang: Swift Build picks the newest Visual Studio itself. Then it runs
  `scripts/package-windows.sh` and the command-line tests against the unzipped `paddock.exe`, and
  keeps the zip as an artifact.
- `go vet ./...` and `go test ./...` in each Go module on `macos-latest`, then
  `GOOS=linux go build ./...` in `paddock-control`, `GOOS=linux go vet ./...` in
  `paddock-guestd-linux` and `GOOS=windows go vet ./...` in `paddock-guestd-windows`.

GitHub's Mac runners are VMs themselves and can't start VMs, so CI runs the unit tests only.
Anything that boots a VM, such as `build`, `serve` and the guest agents, is tested on a Mac with
the smoke test.

## Smoke test

`scripts/smoke.sh` tests the [supported images](../README.md#supported-images) end to end on
this Mac, one at a time. It builds each from its template, serves it with one slot, acquires a
VM and runs a command in it. Where the image has a screen, it also takes a screenshot, opens an
app with input (a terminal on Xfce, the text editor on GNOME, Go to Folder in Finder on macOS,
Notepad from the Run dialog on Windows), types a marker and finds it in the accessibility tree. In
a Windows VM it also runs a task that writes the marker to a file, and checks the commit it brings
back. Debian runs on the [userspace network](network.md), acquired with `--allow example.com`:
from inside the VM, example.com must answer over HTTP, example.org must not resolve, and a request
to example.com's address for example.org must get no answer, with paddock-net logging both
refusals. Then it releases the VM and deletes the image.

```bash
scripts/smoke.sh --macos golden --windows windows
```

- It builds paddock with `scripts/build.sh` first, or tests the binary that `PADDOCK` names.
- It tests the `debian`, `debian-desktop`, `ubuntu` and `ubuntu-desktop` templates, or the ones
  you name. `--macos <image>` adds a macOS image from the paddock home, cloned in, since a macOS
  build needs a password. `--windows <image>` adds a Windows image the same way, since paddock
  can't make one yet; it needs git in the image, for the task.
- It runs in a paddock home of its own, a folder in `$TMPDIR` with your paddock home's cache
  linked in, so your images and a `serve` you run are left alone. The logs and screenshots go in
  another folder there. macOS's limit of two macOS VMs at once still counts both.
- The desktop builds download their packages each time: about 100 MB for Xfce, and 1 to 1.5 GB
  for GNOME. A run of all four templates and a macOS image took about 10 minutes on a Mac Studio.
- The Debian check needs this Mac to reach example.com.
- It prints a table for a pull request: each image's build, boot and restore times, the OS it
  reports, the screen's size and the app whose tree it read. It keeps each image's logs and
  screenshots in the folder it names, and exits with 1 if any image failed.
