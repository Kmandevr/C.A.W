---
title: Dedicated server
summary: caw-server, the optional dedicated server for live sessions: download, run, pair the app, its settings, the admin protocol, the AI connector on it and the caw-mcp bridge (built, pairing from the app too; the app's manager screens are not).
covers: [app/packages/caw_collab/bin/, app/packages/caw_collab/lib/server/, app/packages/caw_collab/lib/server.dart, app/packages/caw_collab/Dockerfile, app/packages/caw_collab/Dockerfile.release, app/test/collab_server_admin_test.dart, app/test/collab_server_bin_test.dart, app/test/collab_mcp_bridge_test.dart, app/test/collab_host_bin_test.dart]
updated: 2026-12-08
---

# Dedicated server

`caw-server` is an optional program that hosts C.A.W's live sessions on a machine that stays on (a home server, a
Raspberry Pi, a VPS), so nobody's phone has to. It speaks the same session protocol as the app's own host
([app](app.md), caw_collab "Transport and identity"). It is managed from the C.A.W app. **[Fact]** The server and
its admin protocol are built and tested (`app/test/collab_server_*_test.dart`). The app pairs with a server from
the Live session sheet's **Saved servers** ([app](app.md), "Join by address and saved servers"); its screens for
managing a paired server are not built yet. Until they are, the admin protocol is reachable through `AdminClient` in
`package:caw_collab/server.dart`.

It was called `caw_host` before 2026-12-08. `bin/caw_host.dart` is still there as an alias, and the
`--config <file>` form runs exactly as before (a JSON config of sessions, no pairing, no admin requests).

## Download

Each GitHub Release attaches, next to the app:

- `caw-server-<version>-linux-x64`, `-linux-arm64` and `-windows-x64.exe`;
- `caw-mcp-<version>-<target>`, the MCP stdio bridge ([below](#the-ai-connector-and-caw-mcp));
- a `.sha256` file for each, also listed as `SHA256 <file>: <hex>` lines in the release notes;
- the container image `ghcr.io/kmandevr/caw-server:<version>` (and `:latest` for a final release), for
  linux/amd64 and linux/arm64.

Builds from Main are also downloadable as the CI artifacts `caw-server-<target>` (job *Server*, in
`.github/workflows/app.yml`). **[Fact]** Each binary is compiled with `dart compile exe` on its own target's runner
and run once (`--version`, `--help`) before upload. The image is made from the same Linux binaries
(`Dockerfile.release`), on the Dart runtime pinned by digest, by a BuildKit image pinned by digest
(`moby/buildkit:v0.35.1`; both digests read from Docker Hub on 2026-12-08). `Dockerfile` builds an image from
source.

## Run

```sh
./caw-server-<version>-linux-x64
```

One command, no config. On the first start it:

- makes its **data folder**: `$XDG_DATA_HOME/caw-server` or `~/.local/share/caw-server` on Linux,
  `%LOCALAPPDATA%\caw-server` on Windows, `~/Library/Application Support/caw-server` on macOS. Use `--data <dir>`
  to choose another. A lock keeps a second server off the same folder.
- writes `settings.json` (every setting, defaults below), the TLS identity `host_identity.json` (members and
  admins pin its fingerprint), `mcp.json` (the AI connector's token), `sessions.json` (sessions the admins opened)
  and, once a device pairs, `admins.json`. Logs go to stdout as one JSON line per event, and to
  `logs/caw-server.log` (rotated) unless that is turned off. No secret is ever logged.
- keeps the data folder owner-only (mode 700, set at every start on Linux and macOS). Each of those files is
  written to a fresh, randomly named file created exclusively and made mode 600 before anything is written, then
  renamed over the old one, so a symbolic link planted at either name is never written through
  (`lib/server/private_file.dart`). On Windows the files take the folder's access list.
- listens on `::` (every interface, IPv6 and IPv4) on port **7420**;
- admits devices from other networks only with an invite or a session password (`internetInvited`). Sessions are
  unlisted unless the host opts in.
- tries to open the port on the router (PCP, NAT-PMP, UPnP IGD) unless `--no-portmap`. It does nothing under
  `--admission lan`.
- prints a **pairing code**, the server's fingerprint, a `caw://pair?...` link and a QR code of the link to the
  terminal (stderr).

Flags (`--help` lists them all) change the saved settings: `--port`, `--bind`, `--admission lan|invited|open`,
`--advertise <address>` (put first in invites and the pairing link), `--no-portmap`/`--portmap`,
`--admin-password-file <file>`, `--pair`, `--pair-from-anywhere`, `--no-qr`, `--qr-light`, `--identity`,
`--check`. SIGINT or SIGTERM stops it cleanly.

**Docker:**

```sh
docker run -d --name caw-server -v caw-server-data:/data -p 7420:7420 ghcr.io/kmandevr/caw-server:<version>
docker logs caw-server   # the pairing code and link
```

The image runs as an unprivileged user and listens on `0.0.0.0` in the container. Docker publishes ports over
IPv4 by default, and a container without IPv6 cannot listen on `::`. Inside Docker's own network the server sees
only the container's addresses, and its port mapping reaches Docker, not the router. So either add
`--advertise <your address>` (repeat `--data /data --bind 0.0.0.0` too, since arguments replace the image's
defaults) and forward the port on the router yourself, or run it with `--network host`.

## Pair the app

Pairing claims the server for a device:

- **Pairing code** (`XXXXX-XXXXX`, 50 random bits in Crockford base32, case and dashes ignored). It works once,
  for 15 minutes, and is dropped when used. Wrong tries count against the address that made them (an IPv6
  address by its /64), not against the code: each address gets 5 wrong tries an hour (`pairing.attempts`), so a
  stranger guessing can't burn the code for the person about to type it. The server prints a new one whenever
  none is live while nobody has paired. Once claimed, it prints none unless started with `--pair`, and an admin
  can ask for one from the app (`admins.pairingCode`). The pairing link
  `caw://pair?v=1&c=<candidates>&f=<fingerprint>&k=<code>` and its QR code carry the addresses, the port and the
  fingerprint, so a scan is all the app needs.
- **Unclaimed servers pair from their own network only.** Until a device has claimed the server, a code is taken
  only from this machine and private networks (loopback, 10/8, 172.16/12, 192.168/16, link-local and this
  machine's own unique local IPv6 prefixes). Shared address space (100.64/10, carrier NAT and overlay VPNs) and
  other unique local IPv6 addresses count as other networks, as in the admission policies; such a try is answered
  `not_from_here` and costs nothing. `--pair-from-anywhere` lifts this for a server you can only reach from
  elsewhere (a VPS); then the code printed on its console is all that stands between it and the internet until
  you pair. **[Assumption]** Where port publishing hides the peer's address (rootless Docker, or Docker's userland
  proxy, hand the server a private bridge address), this check admits everyone who reaches the port. Codes an
  admin asks for work from anywhere.
- **Admin password**, the backup way in, when one is set (`--admin-password-file`, or `admins.setPassword` from
  the app): 12 to 256 characters, kept only as a PBKDF2 hash. Each address gets 5 tries a minute
  (`pairing.passwordTriesPerMinute`), and after its second wrong password in a row it waits 1 s, then 2 s, 4 s and
  so on up to 15 minutes; a right one ends the wait. One address's tries never hold back another's.

The paired device's Ed25519 key becomes an admin, and the app pins the server's certificate fingerprint. Each
side checks the other on every connection. Up to 16 admins; the last one can't be removed.

## Settings

`<data>/settings.json` holds every setting (`ServerSettings`, `lib/server/server_settings.dart`). A read checks
types, ranges and unknown keys, and a bad file stops the start with one line naming the setting. Admins read and
change it with `settings.get` and `settings.set` (a partial patch). Logs, the admin limits, port mapping, the AI
connector and the advertised addresses change at once. The answer lists the rest, which wait for a restart
(`server.restart`).

| Section | Settings (default) |
| --- | --- |
| top level | `port` (7420), `bind` (`::`), `advertise` (up to 4), `admission` (`internetInvited`), `listed` (false), `portMapping` (true), `appVersion` (the release's) |
| `limits` | `maxSessions` (16), `maxConnections` (64), `maxConnectionsPerAddress` (4), `newConnectionsPerSecond` (10), `newConnectionBurst` (32), `maxAdminConnections` (4), `adminRequestsPerMinute` (120) |
| `session` | `maxMembers` (16), `maxKnownMembers` (256), op and message rates and bursts, `inviteTtlMinutes`, `maxInviteUses`, `maxInvites`, `resumeWindowHours`, `defaultRole`, `whoMayHost`, `migration`, `passwordTriesPerMinute` (the session host's own defaults) |
| `storage` | `maxTreeBytes`, `maxBlobBytes`, `blobQuotaBytes` (per session), `maxDataBytes` (0: no cap on the data folder) |
| `mcp` | `enabled` (false), `port` (47615), `bind` (`localhost` or `lan`), `session`, `requestsPerMinute`, `legacyClients`, `activityLog`, `linkAccess` (false) |
| `logs` | `stdout` (true), `file` (true), `fileMaxBytes` (4 MiB), `keep` (1000 lines for the admin's view) |
| `pairing` | `codeMinutes` (15), `attempts` (5 wrong codes an hour per address), `passwordTriesPerMinute` (5 per address) |

**[Fact]** `listed` is stored and reported, but nothing lists sessions publicly yet.

## Admin protocol

Admin connections use the same TLS 1.3 WebSocket and port as members, on their own path (`/caw/1/admin/1`), with
their own message family (`lib/server/admin_protocol.dart`):

- The server greets with `admin-hello`: a 32-byte nonce for this connection, its fingerprint, and whether it is
  claimed.
- `pair` carries the device key, a name, the code or the password, and a signature over the fingerprint, the
  nonce and the name.
- After that, each `req` is `{admin, body, sig}`. The body (`{nonce, seq, op, args}`) is signed with the admin's
  key over the fingerprint. The nonce must be this connection's, and `seq` must rise.
- A request that is unsigned, signed by another key, replayed or made for another connection is refused, and the
  connection closes. Messages are capped at 64 KiB and parsed with depth limits. Requests are answered in order,
  and the rates are limited per connection.
- A connection authenticates by pairing or with its first signed request. Only authenticated connections count
  against `limits.maxAdminConnections`. Until then a connection waits in a pool of 4 (one for this machine and
  private networks, one of its own for everything else), one per address, and has 6 s from its WebSocket upgrade
  to authenticate (`NetHost.adminAuthTimeout`; **[Assumption]** room for a password check on a small ARM board:
  600,000 PBKDF2 rounds took 0.7 s on a desktop CPU, 2026-12-08). The app should connect once it has the code or
  password in hand.

Operations: `status` (version, uptime, listen address, fingerprint, reachability with the candidate addresses and
the port mapping's state, the AI connector, storage), `settings.get`/`set`, `server.restart`,
`sessions.list`/`open`/`end`, `members.kick` (with an optional ban in minutes), `invites.list`/`create`/`delete`,
`logs.read`, `admins.list`/`remove`/`pairingCode`/`setPassword`, `projects.list`/`setLive` and `mcp.info`.
**[Fact]** Projects stored on the server are not built: `projects.list` is empty, and `projects.setLive` answers
`unavailable`.

Invites made by an admin let the invitee straight in at the knock, since nobody is at the server to answer one.
**[Fact]** Knocks with invites that a member made on a server session still have nobody to answer them.

## The AI connector and caw-mcp

With `mcp.enabled`, the server runs C.A.W's AI connector ([AI connector](ai-connector.md)) over the session named
in `mcp.session`. It listens on 127.0.0.1, or on the local network with TLS and a pinned fingerprint
(`mcp.bind: lan`). **[Fact]** It is **read-only** on the server: tools read the session's document (with revisions and
`if_changed_since`; device values, view and warnings are the app's only), edits answer that the server can't make them
yet, and nothing renders. `mcp.info` gives an admin the address, the token
(`regenerateToken` replaces it) and the fingerprint.

**Secret link for ChatGPT** (`mcp.linkAccess`, off by default; [AI connector](ai-connector.md#chatgpt-secret-link)):
ChatGPT's custom MCP servers send no bearer header, so with it on the connector also answers `POST /mcp/<link secret>`
with no header. A server has a stable address, so ChatGPT's server entry keeps working across restarts. It is served
only with `mcp.bind: localhost`: put your own HTTPS reverse proxy or named tunnel with a public certificate in front of
127.0.0.1:`mcp.port`, and have it send `Host: 127.0.0.1` (the connector's DNS-rebinding check; for example Caddy's
`header_up Host 127.0.0.1`, or cloudflared's `httpHostHeader`). With `lan` it is refused, and `mcp.info` says so in
`linkProblem`. Then `mcp.info` gives `linkPath` (`/mcp/caw_link_…`, without a host: the server doesn't know the
public address in front of it); in ChatGPT the server URL is `https://<your host>` plus that path, with "No
authentication". `regenerateLink` makes a new secret (the old link answers 404), and so does turning `linkAccess`
off. The secret is kept in `mcp.json` with the token, and never logged: the server's log says only
`mcp_link_regenerated`. **[Assumption]** your proxy's own access log may record the path: turn it off for that route
or keep the log private.

`caw-mcp` is for AI apps that only launch MCP servers as programs. It reads one JSON-RPC message per line on
stdin, POSTs each to a connector (the app's or the server's) with the bearer token and MCP's headers, and writes
each answer as one line. Options: `--url`, `--token-file`, `--fingerprint`, or the environment variables
`CAW_MCP_URL`, `CAW_MCP_TOKEN` and `CAW_MCP_FINGERPRINT`. There is no `--token`: other programs on the machine can
read a command line, so the token comes from a file or the environment. Plain http is allowed only to this machine.
With a fingerprint, https accepts only that certificate. Lines are capped at 8 MiB and answers at 16 MiB.

## Tests and what only CI checks

`collab_server_admin_test.dart` covers the settings' bounds and round trip, pairing codes (tries per address and
/64), the pairing link, the QR encoder against reference symbols from Python's `qrcode`, the admin store and its
private files, and the admin service over a fake link (code pairing from the server's network while unclaimed,
password pairing with per-address limits and backoff, unsigned, forged and replayed requests, rate limits).
`collab_net_transport_test.dart` checks the admin endpoint's slots over real TLS.
`collab_server_bin_test.dart` starts the real server in a temp folder on loopback and drives it with
`AdminClient`, through to `caw-mcp` and the secret link (on through the settings, answering with no header, a new
secret through `mcp.info`, refused on `lan`, never in the logs or status). `collab_mcp_bridge_test.dart` runs the bridge against a fake endpoint.
**[Fact]** The container images, the arm64 and Windows binaries, and the release and GHCR jobs run only in CI. Port
mapping against a real router and joins from another network have not been tested.
