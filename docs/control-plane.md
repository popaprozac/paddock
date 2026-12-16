# A pool of Macs: the control plane

`paddock-control` is the one place that knows every Mac in a pool. Each Mac's `paddock serve`
links out to it and reports its slots, and every 2 s what it and its VMs use; nothing connects in to
a Mac, so a Mac needs no open port.
People's CLIs and agents log in to it, and from then on `acquire` takes a warm VM from whichever
Mac has one, and the commands that take a VM reach it through the control plane.

```bash
paddock-control run                         # on the Mac or server that runs it
paddock-control join-token                  # there: a one-use token for the next Mac
paddock serve golden --control https://studio.local:7443 --join <token>   # on that Mac, once
paddock serve golden --control https://studio.local:7443                  # on that Mac, after
paddock join https://studio.local:7443 --token <token>                    # or, with serve already running
paddock-control login-token                 # back where it runs: a one-use token for a person
paddock login https://studio.local:7443 --token <token>                   # on their Mac, Linux or Windows machine
paddock hosts                               # there: every Mac and its slots
paddock top                                 # there: every Mac and VM, live
paddock acquire                             # a warm VM from any Mac in the pool
```

## Commands

| Command | What it does |
| --- | --- |
| `paddock-control run [-listen addr] [-name name] [-max-idle 24h] [-state folder]` | Runs the control plane on HTTPS, port 7443 on every address by default, and prints the URLs hosts can use. `-listen` picks one address and port; `-name` adds a name or address the machine is reached by that it can't find itself, such as a MagicDNS name or a load balancer's, and repeats. `-max-idle` is the longest an acquire's `--idle` may ask for, 24h by default, as a Go duration such as `8h` or `90m`; an acquire asking for more is refused, and one asking for nothing gets `serve`'s hour, or `-max-idle` if that's shorter. |
| `paddock-control join-token [-ttl 1h]` | Makes a token one Mac can join with, for an hour by default and 24 hours at most, and prints the `serve` command to run on that Mac. |
| `paddock-control hosts [-json]` | Lists every Mac that joined: online or not, its images, its slots (warm, assigned, cold, held, preparing or empty), macOS and paddock versions; with `-json`, also each slot's image, the Mac's address, cores, memory and free disk, what it and each VM use now, and the client holding each VM. It marks a Mac stale when it's offline and never linked, or hasn't linked for over 7 days, as a re-provisioned or retired Mac leaves behind, and prints the `remove-host` command; it removes nothing itself. |
| `paddock-control remove-host <ID or name>` | Removes a Mac: its link closes at once, the VMs it handed out are no longer anyone's, and it can't link again unless it joins with a new token. |
| `paddock-control login-token [-ttl 1h]` | Makes a token one person's CLI or one agent can log in with, for an hour by default and 24 hours at most, and prints the `paddock login` command to run. |
| `paddock-control clients [-json]` | Lists every CLI or agent that logged in: its open links, when it was last seen and when it logged in. It marks a client stale when it has no links and never linked, as after a login that failed, or hasn't linked for over 7 days, and prints the `remove-client` command; it removes nothing itself. |
| `paddock-control remove-client <ID or name>` | Removes a client: its links close at once, the VMs it holds are released, and it can't connect again unless it logs in with a new token. |
| `paddock login <url> --token <token>` | On a person's Mac, or Linux or Windows machine: logs in to the control plane, so its VM commands use the pool. On a Mac, `Paddock.app`'s Log In… under Pool takes what `login-token` printed, pasted whole. On Linux, the static `paddock` can't resolve a `.local` name that only mDNS answers: give it an address or a DNS name (see [Commands](commands.md)). Logging in again replaces the login. Before it uses the token, it checks it can save the login in `$PADDOCK_HOME/client`, as `serve --join` does for `host`; if it can't, it stops without contacting the control plane, so the token still works. |
| `paddock logout` | The control plane forgets this client and releases its VMs, and this computer forgets the login. |
| `paddock join <url> [--token <token>]` | On a Mac running `serve`: links it to the control plane's pool without a restart, as `serve --control` does at startup. The first time it needs a join token; after that this Mac joins again without one. It lasts until `paddock leave` or `serve` stops: a `serve` started again links only with `--control`. `Paddock.app`'s Join… under This Mac does the same, and adds `--control` to `serve`'s plist so it lasts. |
| `paddock leave [--force]` | Closes this Mac's link to its pool; `serve` goes on serving here alone. While the pool holds VMs on this Mac it refuses and names them; `--force` wipes them first, and the control plane forgets them as soon as the Mac's next report says they're gone. `Paddock.app`'s Leave does the same, asking first while the pool holds VMs here, and takes `--control` out of the plist. |
| `paddock offer on\|off` | Starts or stops this Mac's `serve` handing out VMs, here and to its pool. Off, warm VMs nobody holds stop, and VMs in use run until they're released; the slots keep their saved state, so `on` fills them again in seconds. An acquire meanwhile is refused here, and the pool offers it to another Mac. `Paddock.app`'s Offer VMs switch under This Mac does the same. |
| `paddock hosts [--json]` | Lists the pool's Macs, as `paddock-control hosts` does, stale marks included, from any logged-in Mac. |
| `paddock top [--json]` | Shows every Mac in the pool and each slot's VM, who holds it and what it uses, redrawn every 2 s (see [paddock top](commands.md#watching-with-paddock-top)). |

The admin commands reach the running control plane over a Unix socket in its state folder, so
they run on the machine it runs on, as its user. On a Mac, `--control` on `serve` takes any URL
for the same control plane once it has joined: it trusts the control plane's CA, not one name, so
a laptop can use the LAN name at home and the MagicDNS name away.

## How acquire picks a Mac

Logged in, `acquire` picks the online Mac with the most free warm VMs of the image. With none,
it picks the Mac with the most cold slots of it, and that Mac restores one for the acquire (see
`serve`'s `--warm`); a held slot, with no room to restore, never counts. With nothing free, the
acquire waits its turn, first come first served, and says so. `--image` names the golden image
when the pool serves more than one. A Mac can serve several, and each of its slots counts for its
own image. Update the control plane before the Macs: one from before several images per Mac places
nothing on a Mac serving several, though it still lists its slots, while a newer control plane
works with older Macs, whose slots all count for their one image.
`exec`, `task`, `cp`, `screenshot`, `axtree`, the input
commands, `view`, `renew`, `release` and `paddock mcp` then reach that VM through the control plane,
whichever Mac it runs on. Screenshots and task bundles travel in pieces of 256 KB; a bundle can be
up to 1 GB. If a client leaves before its bundle is all up, or sends more than 1 GB, the control
plane tells the Mac to drop what it has so far. A view runs both ways for as long as its window is
open: frames come down in lines of up to 192 KB of video, and the viewer's acknowledgments and input
go up as they happen. If the viewer's link closes, the control plane tells the Mac to end the view.
A Mac can serve the pool and be logged in to it at once: its host link and its login are kept
apart.

## Where it can run

| Setup | Control plane | URL the Macs use |
| --- | --- | --- |
| Your Macs on one network | one of them | `https://<mac>.local:7443`, found by itself |
| Your Macs anywhere, on Tailscale | one of them | its MagicDNS name, added with `-name`; tailnet addresses are found by themselves |
| A small server on your tailnet | a Linux machine, `GOOS=linux go build` in `paddock-control/` | its MagicDNS name, with `-listen` on its tailnet address so it answers nowhere else |
| A VPC | a Linux service in a private subnet | a private DNS name, with a security group open only to the Macs |

## Running it on a Mac at login

A LaunchAgent starts the control plane each time its user logs in and starts it again if it fails,
as [Running serve at login](hosts.md#running-serve-at-login) does for `serve`. On a Mac that runs
both, load both, in either order: `serve` links again by itself once the control plane is up (see
[When the control plane is down](#when-the-control-plane-is-down)).

1. Save this as `~/Library/LaunchAgents/dev.paddock.control.plist`. Use the path paddock-control
   is at and the user's home folder: launchd doesn't expand `~`, and doesn't read your shell's
   profile, so give `-state` the folder `PADDOCK_HOME` names if you set it. Add a `-name` pair for
   each name `paddock-control run` needs, such as a MagicDNS name, or leave out the two `-name`
   lines.

   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0">
   <dict>
       <key>Label</key>
       <string>dev.paddock.control</string>
       <key>ProgramArguments</key>
       <array>
           <string>/usr/local/bin/paddock-control</string>
           <string>run</string>
           <string>-state</string>
           <string>/Users/paddock/.paddock/control</string>
           <string>-name</string>
           <string>studio.example.ts.net</string>
       </array>
       <key>LimitLoadToSessionType</key>
       <string>Aqua</string>
       <key>RunAtLoad</key>
       <true/>
       <key>KeepAlive</key>
       <dict>
           <key>SuccessfulExit</key>
           <false/>
       </dict>
       <key>StandardOutPath</key>
       <string>/Users/paddock/Library/Logs/paddock-control.log</string>
       <key>StandardErrorPath</key>
       <string>/Users/paddock/Library/Logs/paddock-control.log</string>
   </dict>
   </plist>
   ```

   The keys do what they do for `serve`. The control plane stops cleanly on the signal launchd
   sends, so a stopped agent stays stopped.
2. Load it now. From the next login on, launchd loads it by itself:

   ```bash
   launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.paddock.control.plist
   ```

3. Its log starts with the URLs hosts and clients can use and the CA pin:

   ```bash
   tail -f ~/Library/Logs/paddock-control.log
   ```

To stop it, unload it; the Macs go on serving by themselves until it's back:

```bash
launchctl bootout gui/$(id -u)/dev.paddock.control
```

After you build a new paddock-control, restart it on the new binary:

```bash
launchctl kickstart -k gui/$(id -u)/dev.paddock.control
```

`Paddock.app` shows it under At login in its menu, with the same actions it has for `serve`
(see [Running serve at login](hosts.md#running-serve-at-login)).

## How it keeps the pool safe

- **Encrypted, to one CA.** TLS 1.3 only. On first run the control plane makes its own CA in its
  state folder; the server certificate is remade every hour, signed by that CA, for this
  machine's names and addresses and every `-name`, and within a minute when a Mac or client asks
  for a name or address it doesn't cover, so a new DHCP or Tailscale address works without a
  restart. A join or login token carries the SHA-256 of the CA's public key: a joining Mac
  or a logging-in client trusts that CA and no other, and only for the host in its URL. A
  certificate that doesn't check out stops the link, with the `-name` to add if the control plane
  didn't know that name.
- **A key per Mac and per client, which never leaves it.** When it joins, `serve` makes a P-256
  key with CryptoKit and sends only the public half. The private key stays in
  `$PADDOCK_HOME/host/host.key` (0600, in a 0700 folder). Every link starts with the control
  plane's 32 random bytes, which the Mac signs with that key after the text `paddock-link-v1:`;
  the control plane checks the signature against the key it enrolled. That is the proof a TLS
  client certificate gives, without putting the key in the Keychain. `paddock login` does the
  same with a key of its own in `$PADDOCK_HOME/client/client.key`, signing after
  `paddock-client-v1:`, so a Mac's key can't act as a client, or a client's as a Mac. On Windows
  the key takes its folder's permissions, which in the account's profile folder let in the
  account, SYSTEM and the Administrators group.
- **Tokens.** One use, an hour by default, kept only as a SHA-256, never logged. A join token adds
  a Mac and a login token a client; neither works as the other. A token is 32 random bytes, too
  many to guess, so failed enrollments never stop anyone else's. Until it's used, anyone with a
  token can add a Mac or log in, so pass it only to the Mac or person you add.
- **Nothing without identity.** A caller the control plane doesn't know can reach only enrollment,
  which needs a valid token. Everything else takes an enrolled Mac's or client's signature, or the
  admin socket, which only the control plane's user can open. Until a link has signed, its messages
  can be 4 KB at most, and one address can have 16 links waiting to sign.
- **The VMs, never the Mac.** Down a Mac's link the control plane sends only `serve`'s VM requests
  (acquire, release, renew, exec, axtree, input, screenshot, task, put, get and view), which `serve` checks as
  it checks its own socket's: only VMs it handed out. The Mac refuses a request that names a file,
  and picks its own temporary files for screenshots, bundles and copied files; a copy carries the
  file's bytes, never a path on either Mac.
- **A VM is its acquirer's.** The control plane keeps which client holds each VM, in its state, so
  a restart keeps it. Only that client can use or release the VM; anyone else's request for it is
  refused. A hand-out ends when its client releases the VM or is removed or logs out, when the
  VM's Mac is removed, or when the Mac reports its slots without it, as after its `serve` stops or
  restarts. It also ends when the VM goes unused for its idle time (see `acquire --idle`): its
  Mac's `serve`, which sees every request for it, wipes it and tells the control plane, and the
  client's next request for it says the VM lapsed. The control plane
  keeps a release its Mac didn't answer, as one sent while the Mac was offline, and sends it again
  when the Mac next reports the VM.
- **Removal is immediate.** `remove-host` deletes the Mac's key and closes its link; its next link
  is refused. `remove-client` and `paddock logout` do the same for a client, and release its VMs.
- **State.** Everything is in `~/.paddock/control`, or `-state`, which only the control plane's user
  can read: `ca.key` and `ca.crt`; `state.json`, with each Mac's and client's public key and when it
  last linked (one enrolled before the control plane kept that counts as never linked until it
  links again), the hashes of unused tokens and which client holds each VM, until the VM's Mac
  stops reporting it; `audit.log`, a JSON line for each token made, Mac or client enrolled, refused
  or removed, link opened, refused or closed, VM handed out, released (with why, such as that it
  lapsed) or refused, and request,
  with its client, VM and operation, with no secrets in it; and `admin.sock`. It records at most 10
  refused enrollments and links a minute, so a caller trying again and again can't fill the disk.
- **Everyone logged in sees the pool.** Every client sees every Mac, its slots, what each Mac and
  VM uses, and which client holds each VM, in `paddock hosts` and `paddock top`. The numbers are
  measured on each Mac, never asked of a guest.
- **Your network decides who can reach it.** Run it on the LAN, Tailscale, a VPN or a private
  subnet; don't forward its port to the internet. `-listen` keeps it to one address.

## When the control plane is down

The link never holds up a Mac: while the control plane is down or restarting, `serve` hands out
VMs as before, says once that the link is down, and links again by itself, waiting 1 s, then
twice as long each time up to 30 s. The control plane closes links politely when it stops, so a
Mac can tell that it went away from a dropped network. A restart ends the requests passing
through it, such as a running `exec`; the VMs, and who holds them, carry on. Requests to one Mac
share its link, so a client that reads its answers slowly holds up that Mac's other requests until
it catches up. A Mac reports what it uses every 2 s; one that sends nothing for 90 s, as when its
network drops without a goodbye, is offline until it links again. There is one control plane, keeping its state in one file, so it can't run as
several copies for failover.
