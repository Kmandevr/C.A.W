---
title: AI connector
summary: The local MCP server an AI client uses to read and edit the open project: protocol, security (TLS on the local network), the opt-in Cloudflare Quick Tunnel for cloud AIs, settings, the auto-allow level and Allow once/always/Deny, tools, undo, kept history, the AI as its own member of a live session, and tests (built, no screens yet).
covers: [app/packages/caw_collab/lib/mcp/, app/packages/caw_collab/lib/mcp.dart, app/lib/model/ai/, app/lib/model/templates.dart, app/test/mcp_server_test.dart, app/test/mcp_edits_test.dart, app/test/mcp_fake_workspace.dart, app/test/ai_connector_test.dart, app/test/ai_tunnel_test.dart, app/lib/platform/tunnel_binary.dart, app/android/cloudflared/, app/assets/legal/CLOUDFLARED.txt, app/assets/legal/CLOUDFLARED-THIRD-PARTY.txt, app/lib/model/collab/agent_sink.dart, app/test/collab_agents_test.dart]
updated: 2026-12-08
---

# AI connector

The owner's direction (2026-12-08): an "MCP server plus prompt" that runs locally for the user, with no C.A.W-hosted service, so an AI client the user already has can read the project and build in it. C.A.W has no AI of its own ([CLAUDE.md](../CLAUDE.md)); the connector only answers the user's own client.

**[Fact] Built, not wired:** the core and the app's side exist and are tested; nothing in the app creates an `AiConnector` yet, and there are no screens (their look is the owner's to decide). Off by default.

## Where the code is

- **Core** (`app/packages/caw_collab/lib/mcp/`, one import `package:caw_collab/mcp.dart`): pure Dart, no new dependency. It sits in `caw_collab` because the AI's edits are that package's tree ops on the project schema, and the dedicated server `caw-server` lives there too, which can run this connector over one of its sessions, read-only, next to the `caw-mcp` stdio bridge ([dedicated server](server.md#the-ai-connector-and-caw-mcp)). `settings.dart` and `token.dart` (settings, allow rules and the bearer token), `permissions.dart` (categories, auto-allow levels, rules, the agent's identity, cleaning the AI's text), `native_diff.dart` (the line diff of native source), `rpc.dart` (JSON-RPC errors and replies), `server_core.dart` (the protocol without a transport, the activity log), `http_server.dart` (the listener), `tools.dart`, `workspace.dart` (what the app supplies), `edits.dart` (checking, the requests waiting for the user, undo, kept history), `agent_tools.dart` (C.A.W's tools and the guide every client gets) and `prompt.dart` (the text to copy).
- **App** (`app/lib/model/ai/`): `ai_settings_store.dart` keeps the settings in app-private `ai-connector.json` beside `settings.json` (atomic writes; a missing or damaged file is replaced by defaults with a new token and saved at once); `ai_history_store.dart` keeps the log and settled requests in `ai-history.json`; `ai_workspace.dart` is the open project as the workspace (and turns the higher-level tools into ops with the app's own model, `prepareTrackTemplate` from `templates.dart` included); `ai_tunnel.dart` runs the public tunnel ([below](#public-tunnel-cloudflare-quick-tunnel)); `ai_connector.dart` ties settings, server, tunnel, requests, log, history and prompt together (`AiConnector.forApp(state, appVersion:)`).

## Protocol

**[Fact]** (modelcontextprotocol.io, checked 2026-12-08: revision 2026-07-28, its Streamable HTTP, versioning, discovery, tools and caching pages.) One endpoint, `POST /mcp`, each JSON-RPC message its own request, answered with `application/json` only (never SSE, so it works through a proxy or tunnel that does not stream). A notification gets 202 and no body; GET and DELETE get 405 (the revision has no GET stream and no sessions); a batch (an array) is refused.

- **2026-07-28 requests** carry `io.modelcontextprotocol/protocolVersion` and `clientCapabilities` in `params._meta` (missing: -32602, HTTP 400) and mirror `MCP-Protocol-Version`, `Mcp-Method` and, for `tools/call`, `Mcp-Name` (plain or `=?base64?…?=`) into headers; a missing or different header is -32020 `HeaderMismatch`, HTTP 400. An unknown version is -32022 with `supported` and `requested`, HTTP 400; an unknown method -32601, HTTP 404. Served: `server/discover`, `tools/list`, `tools/call`; results carry `resultType: "complete"` and `serverInfo` in `_meta`, and discover and tools/list carry `ttlMs` and `cacheScope: "private"`. No `ping` (the revision has none).
- **Earlier clients** (2025-03-26, 2025-06-18, 2025-11-25; the `legacyClients` setting, on by default): `initialize` returns the version asked for if served, else 2025-11-25, and no session id is minted; later requests are read by their `MCP-Protocol-Version` header (none: 2025-03-26, as the spec allows) and get `ping`, `tools/list` and `tools/call`, with JSON-RPC errors on HTTP 200. Switched off, `initialize` is refused naming the versions served.
- A tool's failure (a refused edit, rendering unavailable) is a result with `isError: true`; an unknown tool or arguments that don't fit are -32602. A call longer than 6 minutes is stopped.

## Security

- **[Fact]** Binds 127.0.0.1 over plain HTTP unless the user picks the local network: then `0.0.0.0` over **TLS**, with C.A.W's own self-signed P-256 certificate (`HostCertificate` from `lib/net/certificate.dart`, the one live sessions use), made on the first such start and kept in `ai-connector.json` (`tls`). The prompt gives its SHA-256 fingerprint (and `AiConnector.certificatePem` the certificate) to pin: the certificate names no host (no subjectAltName), so a client that only checks a CA chain refuses it, and the user's client must pin or explicitly trust it. Switching from the local network back to localhost makes a new token, so one that crossed the network stops working; `lanWarning` is the text the settings screen shows with the option. Every request needs `Authorization: Bearer <token>`: `caw_mcp_` and 32 random bytes from `Random.secure` as base64url, compared in constant time; a wrong one is 401 with `WWW-Authenticate: Bearer`, and after 30 failures in a minute unauthenticated requests are 429 for the rest of it. Regenerating the token refuses the old one from the next request.
- `Origin`, when sent, must be one the user allowed (none by default) or it is 403 (a JSON-RPC error with no id); an allowed origin gets CORS headers. Bound to 127.0.0.1, the `Host` must be 127.0.0.1, localhost or ::1 (DNS rebinding).
- Limits: body size (the setting, 1 MiB default, 413 by `Content-Length` or while reading), 15 s to send it (408), `application/json` only (415), an `Accept` that rules JSON out (406), JSON nesting 64 levels before the parser runs (the codec's `parseJsonLimited`), the request rate (429 with `Retry-After`), 8 requests in flight (503), tool results at 200,000 characters.
- The activity log (200 entries) holds the client's self-reported name, the method, the tool and the outcome: never arguments or the token. The token lives only in `ai-connector.json` and the prompt the user copies (which can leave it out).
- Text the AI wrote (a request's label and its change lines, node names) is cleaned of control, bidi and zero-width characters and cut (`plainAiText`), and a request's JSON names those fields in `aiText` so the approval prompt can show them as the AI's words. Native source is never cut: the prompt gets every file whole, before and after, with a line diff and a flag for hidden characters.

## Settings

`ConnectorSettings` (version 2, clamped on read; defaults in brackets): enabled [off]; port [47615, **[Assumption]** unused by anything else]; bind localhost or LAN [localhost]; the auto-allow level [reads only]; the Allow-always rules [none]; token and regenerate; the TLS identity (made when needed); requests a minute [120, 10-600]; ops per edit [200, 1-2000]; request size [1 MiB, 16 KiB-8 MiB]; how long a call that needs the user waits before answering "pending" [60 s, 0-300]; pending expiry [30 min]; activity log [on]; earlier clients [on]; allowed browser origins [none]; public tunnel [off; see below].

## Public tunnel (Cloudflare Quick Tunnel)

So a cloud AI can reach the connector on a phone: a claude.ai custom connector is called from Anthropic's cloud, never from the device. **[Fact]** (claude.com connector docs, checked 2026-12-08) it needs public HTTPS on port 443, a hostname with a public IPv4 address (not private or CGNAT), and takes a static `Authorization: Bearer` header on every plan; its URL can't be edited, so a new address means removing the connector and adding it again. Why a Quick Tunnel: [decisions](decisions.md).

- **[Fact] Built, not on a screen yet.** `AiTunnel` (`app/lib/model/ai/ai_tunnel.dart`) runs the bundled cloudflared 2026.12.0 as `tunnel --no-autoupdate --metrics 127.0.0.1:0 --grace-period 2s --loglevel info --url http://127.0.0.1:<port> --http-host-header 127.0.0.1` (flags checked in the pinned release's source), with an app-private empty folder as its home (`<settings dir>/ai-tunnel`, so no config file of the user's is read) and without the `TUNNEL_*` variables cloudflared also reads. Its metrics listener is on loopback only. The token is never on its command line or in its environment.
- **Address:** read from cloudflared's own log (stdout and stderr), only from the line after "Your quick Tunnel has been created!" and only as `https://<lowercase words joined by hyphens>.trycloudflare.com` with nothing after it. It counts as ready only once "Registered tunnel connection" follows, since the address works only from then on.
- **States** (`AiTunnel.status`, a `ValueListenable<TunnelStatus>`): stopped, starting, ready (with `url` and `endpoint`, the URL plus `/mcp`) and failed (with a one-line `reason`: no cloudflared in this build, the process could not start, it exited (with cloudflared's last error line), it did not come up within 60 s, or the connector is on the local network). Stop sends SIGTERM, then kills after 4 s.
- **With the connector:** `AiConnector` starts it when the server starts with `publicTunnel` on, and stops it with the server or when the setting goes off. It runs only while the connector is bound to 127.0.0.1: on the local network it is refused (the LAN listener speaks TLS with a certificate cloudflared would not trust, and the tunnel must not widen what is reachable). Through the tunnel every request comes from loopback with `Host: 127.0.0.1`, so the Host check passes and the token is the gate; the rate, size and in-flight limits apply as before (8 in flight is well under the tunnel's 200). **[Assumption]** claude.ai's calls carry no `Origin` header (a server-to-server call); if they do, it must be added to the allowed origins.
- **Token:** a new one at every tunnel start and stop, saved at once. The AI is given a token that has never been anywhere else, and the one that crossed Cloudflare stops working when the tunnel does (and at the next start even if the app was killed while it ran). The address changes every start anyway, so the connector is added again in claude.ai each time and the new token costs nothing more; a local client must take the new token after a tunnel session.
- **What the user pastes:** `AiConnector.tunnelText()` (`AiTunnel.connectorText`): the endpoint as the connector's URL and `Authorization: Bearer <token>` as its header (claude.ai's API key option); the prompt (`urls()`) lists the tunnel's endpoint first while it is ready. `tunnelWarning` is the one-time text the screen shows before the first start: anyone with the address and token can act as the AI, Cloudflare carries and can see the traffic, it is for testing with no uptime promise, the address changes every start, and each start and stop makes a new token.
- **Where cloudflared comes from:** Android: `libcloudflared.so` in the APK's `nativeLibraryDir` (Android 10+ executes only files the APK installs; `useLegacyPackaging` already unpacks native libraries, `keepDebugSymbols` keeps Gradle from touching it), found through `caw/tunnel` in `MainActivity` (`lib/platform/tunnel_binary.dart`) and run by Dart's `Process`, the same code as on Windows. CI builds it (`app/android/cloudflared/build.sh`): the release's source archive checked by SHA-256 and by the commit `git archive` stamped in it, built with the Go its `go.mod` names (from go.dev, checked by SHA-256) for `GOOS=android GOARCH=arm64` with cgo through NDK r30, so names resolve through bionic (**[Assumption]** from a community report: the stock linux-arm64 build fails on Android for want of `/etc/resolv.conf`; Termux builds for `GOOS=android` too). **[Fact]** (local build, 2026-12-08) the result is a 29 MB PIE executable whose interpreter is `/system/bin/linker64`, needing only `libc.so`, `libdl.so` and `liblog.so`. Windows: the official `cloudflared-windows-amd64.exe` beside `caw.exe`, checked by SHA-256. The pins are in `app.yml`'s `env`. The licences of the Go modules linked into it are all permissive and ship in the app (`assets/legal/CLOUDFLARED-THIRD-PARTY.txt`, from `notices.sh`; [decisions](decisions.md)). A build without it says so (failed: "has no tunnel").
- **Not yet verified on a device:** that the APK's copy runs and reaches Cloudflare on the owner's phone, and that claude.ai's connector completes `initialize`/`tools/list`/`tools/call` through it. Only a run on the phone shows these.

## Permissions

The owner's model (2026-12-08). **[Fact] Built:**

- Every call has a **category**, from least to most: read; edit; destructive (an edit with a `delete`, or an undo that removes what an edit added); render (renders or analyses audio, costing CPU and battery); native (changes or loads native code).
- The user's **auto-allow level** runs what is at or below it without asking. The levels are: nothing; reads only; edits; edits and deletes; everything except native code; everything.
  - Native code sits at the top. In a live session it always asks (below).
  - A change to a C++ component's source that the user's trust store already trusts for that component (`NativeTrustStore.decide`, same dependencies) counts as trusted, and so does a device that loads such a component. Neither asks.
  - **[Fact] Not built:** the project format can't reference a CLAP or VST3 plug-in yet, so no plug-in device can be detected. When one can, it joins `AppAgentWorkspace.isNative`.
- Anything above the level waits: the call answers `pending` after waiting up to the setting. The user answers in the app with **Allow once**, **Allow always** or **Deny** (`AiConnector.allowOnce`, `allowAlways`, `deny`); no tool can.
  - Allow once applies an edit to the project as it is then. It is re-checked, and fails with nothing changed if it no longer applies; if the re-check finds native code the request wasn't asked as (a live session began, or the code's trust went), it waits again as a native-code request, showing the code. For another call, it lets that tool's next call through.
  - Allow always also stores a rule for this agent. It covers that tool alone, or the whole category when the tool is the general `caw_apply_edit`/`caw_undo_edit` or the user picks it.
  - Rules are listed (`AiConnector.rules`) and revoked (`revokeRule`). Both are saved at once.
- At most 16 requests wait at once. A waiting request expires after the setting.
- `caw_status` reports the level and this agent's rules. It shows the project's state only while reads are allowed.

## Tools and edits

Read tools:
- `caw_status`, `caw_project_summary` and `caw_list_tracks`.
- `caw_read_node`: a node to depth 3; large values are left out unless one `field` is asked for.
- `caw_read_code`: a pattern's `source`.
- `caw_schema`, `caw_list_templates` and `caw_list_components` (devices' parameters and ranges).
- `caw_propose_edit`.

Higher-level edits:
- `caw_add_track`: empty, or from a track template.
- `caw_write_pattern`: replaces a pattern's code, or adds a pattern. The code must keep its pattern header, since the project keeps only pattern modules.
- `caw_set_parameter`: checked against the parameter's range.
- `caw_set_track`: name, volume, pan, mute and solo.
- `caw_add_device`.

General edits: `caw_apply_edit`, `caw_edit_status`, `caw_list_edits` and `caw_undo_edit`.

Rendering: `caw_render` and `caw_analyse`, both "unavailable" from `UnavailableRenderer`.

- **The project as the AI sees it** is the shared tree ([app](app.md), "Project as a shared tree": `ProjectTree.toTree`).
  - An edit is a list of tree ops (`set`, `insert`, `move`, `delete`, `revive`, `text`) as JSON without the header.
  - The connector fills in the author, which is the agent's id.
  - An insert that gives no node id gets one, with the kind's prefix: track `t`, clip `c`, audio clip `ac`, pattern `p`, device `d`, send `s`, lane `al`. A track, clip, audio clip or pattern also gets its `id` field. An insert that gives no key gets one that appends.
  - A higher-level tool's ops come from the app: it applies the action to a copy of the project with its own model, then diffs the trees (`treeDiff`).
  - Either way, ops apply in order to one copy of the tree, each through the tree's checks. The native check looks at the tree just before each op. The copy must then read back as a project (`ProjectTree.fromTree`, the file's own reader). A repeated or empty C++ `component_id` is refused, and such a component is never trusted.
  - The diff is one line per op.
- **Applying:** `AppAgentWorkspace.commit` turns the tree into a project and applies it through `AppState.applySessionSong`, the path another author's change takes.
  - It is one edit, sent to the engine and saved.
  - It is no step of the user's undo, and the user's own steps skip every node it touched (each counted as changed whole).
  - Each edit carries the **agent's identity** (`AgentIdentity`: id, name, owner). For now there is one identity, `agent`; in a live session it is the agent member below.
  - Once settled, a request drops the checked tree and the before/after values of its change lines. An applied edit keeps only what its undo needs.
- **Undo** stays apart from the user's own undo (owner, 2026-12-08).
  - Each applied edit keeps its ops' inverses and the state of every node it touched.
  - Undo applies the inverses, reversed, as a new request with the category they really have, so undoing an insert needs the delete permission.
  - It is refused when a node the edit changed has changed since, or when something was put inside what the edit added (it would hide it), and it names what.
  - An undo that waited for the user is checked again when allowed.
  - An AI undoes only its own edits, on the project they were made on. The user's undo from the app (`AiConnector.undo`) needs no approval.
- **Kept history:** while the activity log is on, the log (200 entries) and the last 100 settled requests are kept in app-private `ai-history.json`, capped at 4 MiB.
  - An applied edit keeps what its undo needs, so it can still be undone after a restart.
  - The file is written a moment after each change.
  - It is read back as untrusted: anything malformed is skipped.
  - Turning the log off deletes the file.
- **[Assumption]** Edits are refused while the app is starting or its history is held (a take, a preview).

## In a live session

The owner's model (2026-12-08): the AI is its own member, owned by the person who brought it ([decisions](decisions.md), 2026-12-08 "AI agents as session members"; the protocol side is in [app](app.md), "AI agents as members"). **[Fact] Built, no screens:**

- When the open project is a live session's song (`AgentWorkspace.liveSession`, true while the song bridge bridges), `AppStateAgentHost.applyAgentProject` hands the edit to `AppState.agentSessionSink` (the song bridge, `app/lib/model/collab/agent_sink.dart`) instead of applying it. The bridge sends this user's own pending edits first, then diffs the AI's project against the open project it was made on (not the session's view, so another member's change that came down and isn't in the project yet stays), checks that every op applies to the view (all or none) and sends each op with `SyncClient.edit(op, as: <agent id>)` through the owner's link, so the ops carry the agent's id (`agentIdOf(owner, identity id)`), never the owner's. The open project follows at once, as no step of the user's undo.
- The connector's permission levels, rules and Allow once/always/Deny still run first, on the owner's device. In a session **native code always asks**: no level, rule or trust choice lets it through.
- The first edit before the AI is a member brings it in (`bringAgent`, signed with the owner's device key) and fails asking the AI to retry; a refused AI or a 1.0 host fails the edit with the reason. Nothing then goes up as the owner's.
- The sink is also the screens' controller: `bringAgent` (with the grants the owner gives it, within the owner's), `dropAgent`, `agents` (this member's agents and the session's, each attestation checked), `agentEdits` (this device's AI edits in the session) and `undoAgentEdit` (as the owner, or as the AI) and `undoByAuthor` (the session's owner or a member who manages access undoes anyone's). Undo by author is refused with the reason when a later change depends on the edit.
- The connector's own undo (`caw_undo_edit`, `AiConnector.undo`) still works in a session: its inverses go up as the agent's ops.
- Outside a session nothing changes.

## Tests

`app/test/mcp_server_test.dart` (over real HTTP on a loopback port: discover, tools/list and tools/call, header, version, capability and method errors, `initialize` and earlier requests, legacy off, token, regenerated token, Origin, Host, size, malformed JSON, batches, methods, paths, content type, rate limit), `app/test/mcp_edits_test.dart` (the levels, Allow once/always/Deny, rule scope and revoke, reads asking, waiting, expiry, approval re-check on the project and its id, deletes, native and its whole source and diff, cleaned AI text, undo as a delete, undo refused when it would hide or overwrite, an approved undo re-checked, another agent's edit, settled edits releasing memory, history round trip, the higher-level tools, made ids and keys, refusals, the read tools) over `mcp_fake_workspace.dart`, `app/test/collab_agents_test.dart` (native code asking in a session whatever the level, rule or trust, and an approved edit whose re-check finds it waiting again as native code; the session side is listed in [app](app.md)), `app/test/collab_song_bridge_test.dart` (a connector edit on a member's device going up as the AI's ops, no step of the user's undo, and its owner undoing it; the AI's edit and the user's own keeping another member's change that came down before it was pulled), `app/test/ai_tunnel_test.dart` (cloudflared's log lines in the pinned release's format: the address only from the box and only in its exact shape, the registered connection, the last error; starting, ready, stop, a stop that has to kill, no binary, a spawn failure, exits before and after ready, the start timeout, a replaced start; a real process's stderr and SIGTERM; the command line and environment; the pasted text; with the connector: start and stop with the setting, a new token at each, the endpoint first in the prompt, refused on the local network, and the Host cloudflared sends accepted while the tunnel's own name is refused), and `app/test/ai_connector_test.dart` (settings and rules round trip, defaults and clamping, the rate cap, the token, the store, the workspace over a real `ProjectDoc` with the agent's identity, the native trust gate, repeated component ids, every higher-level action, start, serve, regenerate and stop, TLS on the local network with a pinned fingerprint and the new token on leaving it, Allow always and revoke saved, history across restarts and its removal, the prompt).
