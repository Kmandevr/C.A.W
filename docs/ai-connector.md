---
title: AI connector
summary: The local MCP server an AI client uses to read and edit the open project: protocol, security, settings, tools, Ask and Direct edits, undo and tests (built, no screens yet).
covers: [app/packages/caw_collab/lib/mcp/, app/packages/caw_collab/lib/mcp.dart, app/lib/model/ai/, app/test/mcp_server_test.dart, app/test/mcp_edits_test.dart, app/test/mcp_fake_workspace.dart, app/test/ai_connector_test.dart]
updated: 2026-12-08
---

# AI connector

The owner's direction (2026-12-08): an "MCP server plus prompt" that runs locally for the user, with no C.A.W-hosted service, so an AI client the user already has can read the project and build in it. C.A.W has no AI of its own ([CLAUDE.md](../CLAUDE.md)); the connector only answers the user's own client.

**[Fact] Built, not wired:** the core and the app's side exist and are tested; nothing in the app creates an `AiConnector` yet, and there are no screens (their look is the owner's to decide). Off by default.

## Where the code is

- **Core** (`app/packages/caw_collab/lib/mcp/`, one import `package:caw_collab/mcp.dart`): pure Dart, no new dependency. It sits in `caw_collab` because the AI's edits are that package's tree ops on the project schema, and the standalone `caw_host` program lives there too. `settings.dart` and `token.dart` (settings and the bearer token), `rpc.dart` (JSON-RPC errors and replies), `server_core.dart` (the protocol without a transport, the activity log), `http_server.dart` (the listener), `tools.dart`, `workspace.dart` (what the app supplies), `edits.dart` (checking, the approval queue, undo), `agent_tools.dart` (C.A.W's tools and the guide every client gets) and `prompt.dart` (the text to copy).
- **App** (`app/lib/model/ai/`): `ai_settings_store.dart` keeps the settings in app-private `ai-connector.json` beside `settings.json` (atomic writes; a missing or damaged file is replaced by defaults with a new token and saved at once); `ai_workspace.dart` is the open project as the workspace; `ai_connector.dart` ties settings, server, edits, log and prompt together (`AiConnector.forApp(state, appVersion:)`).

## Protocol

**[Fact]** (modelcontextprotocol.io, checked 2026-12-08: revision 2026-07-28, its Streamable HTTP, versioning, discovery, tools and caching pages.) One endpoint, `POST /mcp`, each JSON-RPC message its own request, answered with `application/json` only (never SSE, so it works through a proxy or tunnel that does not stream). A notification gets 202 and no body; GET and DELETE get 405 (the revision has no GET stream and no sessions); a batch (an array) is refused.

- **2026-07-28 requests** carry `io.modelcontextprotocol/protocolVersion` and `clientCapabilities` in `params._meta` (missing: -32602, HTTP 400) and mirror `MCP-Protocol-Version`, `Mcp-Method` and, for `tools/call`, `Mcp-Name` (plain or `=?base64?…?=`) into headers; a missing or different header is -32020 `HeaderMismatch`, HTTP 400. An unknown version is -32022 with `supported` and `requested`, HTTP 400; an unknown method -32601, HTTP 404. Served: `server/discover`, `tools/list`, `tools/call`; results carry `resultType: "complete"` and `serverInfo` in `_meta`, and discover and tools/list carry `ttlMs` and `cacheScope: "private"`. No `ping` (the revision has none).
- **Earlier clients** (2025-03-26, 2025-06-18, 2025-11-25; the `legacyClients` setting, on by default): `initialize` returns the version asked for if served, else 2025-11-25, and no session id is minted; later requests are read by their `MCP-Protocol-Version` header (none: 2025-03-26, as the spec allows) and get `ping`, `tools/list` and `tools/call`, with JSON-RPC errors on HTTP 200. Switched off, `initialize` is refused naming the versions served.
- A tool's failure (a refused edit, rendering unavailable) is a result with `isError: true`; an unknown tool or arguments that don't fit are -32602. A call longer than 6 minutes is stopped.

## Security

- **[Fact]** Binds 127.0.0.1 unless the user picks the local network (`0.0.0.0`). Every request needs `Authorization: Bearer <token>`: `caw_mcp_` and 32 random bytes from `Random.secure` as base64url, compared in constant time; a wrong one is 401 with `WWW-Authenticate: Bearer`, and after 30 failures in a minute unauthenticated requests are 429 for the rest of it. Regenerating the token refuses the old one from the next request.
- `Origin`, when sent, must be one the user allowed (none by default) or it is 403 (a JSON-RPC error with no id); an allowed origin gets CORS headers. Bound to 127.0.0.1, the `Host` must be 127.0.0.1, localhost or ::1 (DNS rebinding).
- Limits: body size (the setting, 1 MiB default, 413 by `Content-Length` or while reading), 15 s to send it (408), `application/json` only (415), an `Accept` that rules JSON out (406), JSON nesting 64 levels before the parser runs (the codec's `parseJsonLimited`), the request rate (429 with `Retry-After`), 8 requests in flight (503), tool results at 200,000 characters.
- The activity log is in memory (200 entries) and holds the client's self-reported name, the method, the tool and the outcome: never arguments or the token. The token lives only in `ai-connector.json` and the prompt the user copies (which can leave it out).

## Settings

`ConnectorSettings` (clamped on read; defaults in brackets): enabled [off]; port [47615, **[Assumption]** unused by anything else]; bind localhost or LAN [localhost]; edits Blocked (read-only), Ask or Direct [Ask]; deletes the same, never looser than edits in effect [Ask]; token and regenerate; requests a minute [120, 10-6000]; ops per edit [200, 1-2000]; request size [1 MiB, 16 KiB-8 MiB]; how long an Ask call waits for the user before answering "pending" [60 s, 0-300]; pending expiry [30 min]; activity log [on]; earlier clients [on]; allowed browser origins [none]; public tunnel [off: a setting only, nothing reads it]. Reading is always allowed while the connector runs. Native code always asks (below); no setting changes that.

## Tools and edits

Tools: `caw_status`, `caw_project_summary`, `caw_list_tracks`, `caw_read_node` (a node to depth 3; large values left out unless one `field` is asked for), `caw_read_code` (a pattern's `source`), `caw_schema`, `caw_propose_edit`, `caw_apply_edit`, `caw_edit_status`, `caw_list_edits`, `caw_undo_edit`, `caw_render` and `caw_analyse` (both "unavailable" from `UnavailableRenderer`).

- **The project as the AI sees it** is the shared tree ([app](app.md), "Project as a shared tree": `ProjectTree.toTree`). An edit is a list of tree ops (`set`, `insert`, `move`, `delete`, `revive`, `text`) as JSON without the header; the connector fills author `agent`, a node id for an insert that gives none (the kind's prefix: track `t`, clip `c`, audio clip `ac`, pattern `p`, device `d`, send `s`, lane `al`; a track's, clip's, audio clip's or pattern's `id` field too) and a key that appends. Ops apply in order to a copy, each through the tree's checks; the copy must then read back as a project (`ProjectTree.fromTree`, the file's own reader). The diff is one line per op.
- **Categories:** an edit with a `delete` is destructive; one that sets the project's `cpp_components` with a source the user's trust store doesn't already trust for that component (`NativeTrustStore.decide`) is native. Blocked refuses; Direct applies at once; Ask queues it, and the call waits up to the setting, then answers `pending` for `caw_edit_status`. Native always asks, even in Direct. At most 16 wait at once.
- **Approval:** only the app resolves one (`AiConnector.approve`, `reject`); no tool can. An approved edit is re-checked against the project as it is then: if it no longer applies it fails and nothing changes.
- **Applying:** `AppAgentWorkspace.commit` turns the tree into a project and applies it through `AppState.applySessionSong`, the path another author's change takes: one edit sent to the engine and saved, no step of the user's undo, and the user's own steps skip every node it touched (each counted as changed whole).
- **Undo:** each applied edit keeps its ops' inverses and the state of every node it touched. Undo applies the inverses, reversed, only while those nodes are as the edit left them, and otherwise names what changed since. The AI's undo is an edit and needs the edit permission; the user's undo from the app (`AiConnector.undo`) does not. The last 100 edits are kept, in memory.
- **[Assumption]** Edits are refused while the app is starting or its history is held (a take, a preview). In a live session the AI's edit reaches the session as this user's.

## Tests

`app/test/mcp_server_test.dart` (over real HTTP on a loopback port: discover, tools/list and tools/call, header, version, capability and method errors, `initialize` and earlier requests, legacy off, token, regenerated token, Origin, Host, size, malformed JSON, batches, methods, paths, content type, rate limit), `app/test/mcp_edits_test.dart` (Ask and Direct, waiting, approval re-check, decline, expiry, read-only, deletes, native, made ids and keys, refusals, undo and its conflict check, the user's undo, the read tools) over `mcp_fake_workspace.dart`, and `app/test/ai_connector_test.dart` (settings round trip, defaults and clamping, the token, the store, the workspace over a real `ProjectDoc`, the native trust gate, start, serve, regenerate and stop, the prompt).
