---
title: AI connector
summary: The local MCP server an AI client uses to read and edit the open project: protocol, security (TLS on the local network), settings, the auto-allow level and Allow once/always/Deny, tools, undo, kept history, its screens (Settings › AI, the AI helper sheet, the permission prompt) and tests.
covers: [app/packages/caw_collab/lib/mcp/, app/packages/caw_collab/lib/mcp.dart, app/lib/model/ai/, app/lib/model/templates.dart, app/lib/ui/ai/, app/lib/ui/settings/ai_settings.dart, app/test/mcp_server_test.dart, app/test/mcp_edits_test.dart, app/test/mcp_fake_workspace.dart, app/test/ai_connector_test.dart, app/test/ai_screens_test.dart, app/test/ai_screens_fixture.dart, app/test/ai_goldens_test.dart]
updated: 2026-12-08
---

# AI connector

The owner's direction (2026-12-08): an "MCP server plus prompt" that runs locally for the user, with no C.A.W-hosted service, so an AI client the user already has can read the project and build in it. C.A.W has no AI of its own ([CLAUDE.md](../CLAUDE.md)); the connector only answers the user's own client.

**[Fact] Built and wired:** the core, the app's side and its screens (owner's choices, 2026-12-08; [below](#screens)). The app makes one connector at start; it is off by default and listens only once the user turns it on.

## Where the code is

- **Core** (`app/packages/caw_collab/lib/mcp/`, one import `package:caw_collab/mcp.dart`): pure Dart, no new dependency. It sits in `caw_collab` because the AI's edits are that package's tree ops on the project schema, and the dedicated server `caw-server` lives there too, which can run this connector over one of its sessions, read-only, next to the `caw-mcp` stdio bridge ([dedicated server](server.md#the-ai-connector-and-caw-mcp)). `settings.dart` and `token.dart` (settings, allow rules and the bearer token), `permissions.dart` (categories, auto-allow levels, rules, the agent's identity, cleaning the AI's text), `native_diff.dart` (the line diff of native source), `rpc.dart` (JSON-RPC errors and replies), `server_core.dart` (the protocol without a transport, the activity log), `http_server.dart` (the listener), `tools.dart`, `workspace.dart` (what the app supplies), `edits.dart` (checking, the requests waiting for the user, undo, kept history), `agent_tools.dart` (C.A.W's tools and the guide every client gets) and `prompt.dart` (the text to copy).
- **App** (`app/lib/model/ai/`): `ai_settings_store.dart` keeps the settings in app-private `ai-connector.json` beside `settings.json` (atomic writes; a missing or damaged file is replaced by defaults with a new token and saved at once); `ai_history_store.dart` keeps the log and settled requests in `ai-history.json`; `ai_workspace.dart` is the open project as the workspace (and turns the higher-level tools into ops with the app's own model, `prepareTrackTemplate` from `templates.dart` included); `ai_connector.dart` ties settings, server, requests, log, history and prompt together (`AiConnector.forApp(state, appVersion:)`; `close` stops it, denying what waits, and writes the history); `ai_app.dart` holds the app's one connector (`AiApp.current`), made in `main.dart` and closed with the app.
- **Screens** (`app/lib/ui/ai/`, `app/lib/ui/settings/ai_settings.dart`): below.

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

`ConnectorSettings` (version 2, clamped on read; defaults in brackets): enabled [off]; port [47615, **[Assumption]** unused by anything else]; bind localhost or LAN [localhost]; the auto-allow level [reads only]; the Allow-always rules [none]; token and regenerate; the TLS identity (made when needed); requests a minute [120, 10-600]; ops per edit [200, 1-2000]; request size [1 MiB, 16 KiB-8 MiB]; how long a call that needs the user waits before answering "pending" [60 s, 0-300]; pending expiry [30 min]; activity log [on]; earlier clients [on]; allowed browser origins [none]; public tunnel [off: a setting only, nothing reads it].

## Permissions

The owner's model (2026-12-08). **[Fact] Built:**

- Every call has a **category**, from least to most: read; edit; destructive (an edit with a `delete`, or an undo that removes what an edit added); render (renders or analyses audio, costing CPU and battery); native (changes or loads native code).
- The user's **auto-allow level** runs what is at or below it without asking. The levels are: nothing; reads only; edits; edits and deletes; everything except native code; everything.
  - Native code sits at the top.
  - A change to a C++ component's source that the user's trust store already trusts for that component (`NativeTrustStore.decide`, same dependencies) counts as trusted, and so does a device that loads such a component. Neither asks.
  - **[Fact] Not built:** the project format can't reference a CLAP or VST3 plug-in yet, so no plug-in device can be detected. When one can, it joins `AppAgentWorkspace.isNative`.
- Anything above the level waits: the call answers `pending` after waiting up to the setting. The user answers in the app with **Allow once**, **Allow always** or **Deny** (`AiConnector.allowOnce`, `allowAlways`, `deny`); no tool can.
  - Allow once applies an edit to the project as it is then. It is re-checked, and fails with nothing changed if it no longer applies. For another call, it lets that tool's next call through.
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
  - Each edit carries the **agent's identity** (`AgentIdentity`: id, name, owner). For now there is one identity, `agent`. An AI joining a live session as its own member is a later batch.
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
- **[Assumption]** Edits are refused while the app is starting or its history is held (a take, a preview). In a live session the AI's edit reaches the session as this user's.

## Screens

The owner's choices (2026-12-08), built on the control kit ([UI design](ui.md#control-kit)):

- **Settings › AI** (`ai_settings.dart`; cards AI connector and Access): the connector on or off (with why it isn't listening, a taken port); where it listens, **This device only** or **Local network**, with `lanWarning` under it; **Runs without asking**, the six levels as segments (Nothing, Reads, Edits, Edits and deletes, All but code, Everything); **Always allowed**, each rule in plain words ("Edit the song", "Every request of this kind, from AI clients with this token" or "Only through caw_set_track") with ✕ to revoke; **Token** with **New token**; **Activity log** on or off (off deletes it). With no connector (Settings opened alone) the rows show, disabled.
- **AI helper…** (`ai_helper_sheet.dart`), in the project menu beside Live session…, a glass sheet: the connector on or off; while on, **Address** and **Token** each with copy (the token dots until **Show**), **Copy the prompt** and, on the local network, the **Certificate fingerprint**; **Waiting for you** (each opens its prompt); **Connected**, the newest five clients in the activity log with their last request's time (or a note that the log is off); **The AI's edits**, applied edits newest first, each with **Undo** (`AiConnector.undo`: no approval, not a step of the user's undo; a refusal, such as something changed since, shows its reason and changes nothing).
- **The permission prompt** (`ai_permission_sheet.dart`, `ai_prompt_host.dart`): `AiPromptHost` sits above the shell (`main.dart`), so when a request waits its bottom sheet rises over whatever is in front, and playback goes on. One sheet at a time, oldest first, with "1 of N waiting". It names the AI (the client's own name), what it wants by category in plain words ("Claude wants to edit the song"; reads, edits, "delete things", "render or analyse audio", "run or change code on this device"), the AI's label and change lines quoted as **In the AI's words**, and native source as its whole diff (added lines in the accent, removed in the danger colour, a warning for hidden characters). **Deny**, **Allow once** and **Allow always**, whose text says what it covers ("Always allow Claude to edit the song"): it calls `allowAlways(id, wholeCategory: true)`, a rule for the whole category, not the tool. A request settled elsewhere (the helper, expiry, the connector stopping) closes its sheet; a sheet swiped away puts that request off (it waits in the helper) and the next shows.
- **[Fact]** A rule is stored for the agent identity, and today every client holding the token is the one identity `agent` (above), so "Always allow Claude …" also lets another client with the same token through for that category; the rule list says "from AI clients with this token". Per-AI identities come with AIs as session members.
- **[Assumption]** Android: the listener needs only the INTERNET permission the app already has, and works while C.A.W is in front. In the background Android may freeze the app's process (cached apps), so a client may get no answer until it comes back; no foreground service keeps it listening (only playback and recording run one).

## Tests

`app/test/mcp_server_test.dart` (over real HTTP on a loopback port: discover, tools/list and tools/call, header, version, capability and method errors, `initialize` and earlier requests, legacy off, token, regenerated token, Origin, Host, size, malformed JSON, batches, methods, paths, content type, rate limit), `app/test/mcp_edits_test.dart` (the levels, Allow once/always/Deny, rule scope and revoke, reads asking, waiting, expiry, approval re-check on the project and its id, deletes, native and its whole source and diff, cleaned AI text, undo as a delete, undo refused when it would hide or overwrite, an approved undo re-checked, another agent's edit, settled edits releasing memory, history round trip, the higher-level tools, made ids and keys, refusals, the read tools) over `mcp_fake_workspace.dart`, `app/test/ai_screens_test.dart` (Settings › AI changing the level, the bind, the log and on/off, rules listed and revoked, a new token, the rows with no connector; the helper's token hidden until shown, address, waiting requests, connected clients, Undo and a refused Undo; the prompt's queue with Deny, Allow once and Allow always as a whole-category rule, native source with its diff, a request settled elsewhere closing its sheet and one put off; a request over the real HTTP server raising the prompt and Allow once applying it), `app/test/ai_goldens_test.dart` (phone goldens of Settings › AI, the helper and the prompt for an edit and for native code) and `app/test/ai_connector_test.dart` (settings and rules round trip, defaults and clamping, the rate cap, the token, the store, the workspace over a real `ProjectDoc` with the agent's identity, the native trust gate, repeated component ids, every higher-level action, start, serve, regenerate and stop, TLS on the local network with a pinned fingerprint and the new token on leaving it, Allow always and revoke saved, history across restarts and its removal, the prompt).
