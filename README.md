# TaskDesk

A shared task desk for people and local agents. Edit tasks in the macOS app and
let an agent read or update the same SQLite database through MCP. REST and a
Server-Sent Events (SSE) change feed are available to other local clients.

**macOS Tier 1 Preview** includes the native desktop and local server. A
[TSX slice](#the-tsx-slice) runs one `TaskDeskSlice.tsx` on macOS and in the
browser against the same server. It is built from source and is not part of the
preview package. **Windows is Tier 2**, planned for later.

## Get started in three minutes

### From the macOS preview ZIP

1. Get `TaskDesk-macOS-Preview.zip` from a shared build or the
   **TaskDesk-macOS-Preview** artifact of a successful macOS CI run. If GitHub
   wraps the artifact in a download ZIP, extract it to get the preview ZIP.
2. Extract the preview ZIP. Open Terminal in the extracted
   `TaskDesk-macOS-Preview` folder and run `./start-taskdesk.sh`.
3. Edit a task and use **Copy STDIO MCP Cmd** in the top bar to get the command
   for your agent.

The package includes the app, server and launcher. `PREVIEW-README.md` records the
build's CPU architecture, minimum macOS version and ad-hoc signing details.
Tasks persist at `~/Library/Application Support/TaskDesk/taskdesk.db`. The
launcher prints the loopback URL and stops the server when the app quits or
when you press Ctrl-C.

### From source

On an Apple silicon Mac with the Xcode command-line tools, MoonBit
`1.0.0-rc2+ca74ebe6d` and Python 3 installed, run these commands from the parent
folder that will hold the three repositories.

```sh
git clone https://github.com/z23cc/taskdesk.git
git clone --branch main https://github.com/z23cc/nativebit.git
git clone --branch main https://github.com/z23cc/op_binding.git
cd taskdesk
moon update
bash scripts/run.sh
```

The source launcher builds the server and app, starts a local server and opens
the task window. It stores tasks in `_build/taskdesk.db` and prints the URL and
STDIO command. A new database starts with three example tasks seeded once.

## Connect Claude Code or Codex

Use the absolute executable and database paths from **Copy STDIO MCP Cmd** or
the source launcher's output. The examples below use an extracted preview in
`/Users/you/Downloads`. Replace both paths for your machine. The database path
must match the running desktop's server so the agent sees the same tasks.

**Claude Code** accepts this JSON in the project's `.mcp.json`.

```json
{
  "mcpServers": {
    "taskdesk": {
      "type": "stdio",
      "command": "/Users/you/Downloads/TaskDesk-macOS-Preview/taskdesk-server",
      "args": ["--stdio", "--db", "/Users/you/Library/Application Support/TaskDesk/taskdesk.db", "--subject", "agent-stdio"]
    }
  }
}
```

**Codex** reads the following entry in `~/.codex/config.toml`.

```toml
[mcp_servers.taskdesk]
command = "/Users/you/Downloads/TaskDesk-macOS-Preview/taskdesk-server"
args = ["--stdio", "--db", "/Users/you/Library/Application Support/TaskDesk/taskdesk.db", "--subject", "agent-stdio"]
```

To register the same server with the Codex CLI, run the following.

```sh
codex mcp add taskdesk -- \
  "/Users/you/Downloads/TaskDesk-macOS-Preview/taskdesk-server" \
  --stdio --db "/Users/you/Library/Application Support/TaskDesk/taskdesk.db" \
  --subject agent-stdio
```

See [Claude Code MCP setup](https://code.claude.com/docs/en/mcp) and
[Codex MCP setup](https://developers.openai.com/codex/mcp/) for client details.

### Streamable HTTP MCP

For an HTTP-enabled MCP client, use the launcher's printed origin followed by
`/mcp` and set `Authorization: Bearer agent-bot`. For example, initialize a
connection against a server listening at `127.0.0.1:8787`. Substitute the
actual port when using either launcher.

```sh
curl --fail-with-body http://127.0.0.1:8787/mcp \
  -H 'Authorization: Bearer agent-bot' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"taskdesk-preview","version":"0.1.0"}}}'
```

## Verified preview capabilities

- Create, update and delete tasks from the macOS desktop, including all form
  controls, field-level validation, and two-step delete confirmation.
- Share one SQLite database between REST, Streamable HTTP MCP and a separate
  STDIO MCP process. The automated macOS end-to-end suite observed **0.23 s**
  from a separate STDIO write to the corresponding SSE event in one run.
- Resume SSE after a dropped connection and refresh when the cursor is out of date.
- Replay a pending write with its original idempotency key after a lost response
  and server restart. The desktop end-to-end suite checks that the replay returns
  the original receipt without a duplicate write.
- Keep unsaved edits through a revision conflict and keep the write-only audit note
  out of saved drafts, responses and SQLite.

## Repository layout

```
taskdesk/
├── moon.work          # workspace: spec + server
├── spec/              # z23cc/taskdesk_api_spec — pure 3-target contract (webbit only)
├── server/            # z23cc/taskdesk_server  — native service (-lsqlite3)
│   ├── sqlite_store/  # NUL-safe libsqlite3 stub + single-transaction task store
│   ├── hub/           # in-process commit notifier (0 ms SSE wakeup)
│   ├── app/           # App, policies, Router, /events SSE, /ping
│   └── cmd/main/      # CLI: --http | --stdio
├── desktop/           # z23cc/taskdesk_desktop — macOS window (op_binding + NativeBit)
│   ├── moon.work      # its own workspace: . + ../spec + ../../op_binding + ../../nativebit
│   ├── contract.mbt   # the five shared OpSpecs frozen into contracts and routes
│   ├── sse.mbt        # SseClient link: backoff, resync, auth revocation
│   ├── app.mbt        # state, update, and the one event-loop tick
│   ├── view.mbt       # top bar, list, full-widget form, recovery panels
│   └── smoke.mbt      # --smoke: the same code driven without a window
├── clients/tsx/       # TSX slice: one TaskDeskSlice.tsx on macOS (QuickJS-NG) and Web (Wasm GC)
│   ├── src/           # TaskDeskSlice.tsx and its generated contract types
│   ├── shared/        # op_binding RuntimeBridge behind NativeBit's FormPort, list feed
│   ├── macos/         # taskdesk_tsx.exe host
│   └── web/           # taskdesk_tsx.wasm host page, served by serve_web.mjs
└── scripts/           # source launcher, end-to-end checks and preview packaging
```

`desktop/` is a separate module with its own workspace so the root workspace stays
`spec` + `server`. Build it from `desktop/`, always scoped to the current package, so a
sibling checkout is never written to:

```sh
cd desktop && moon check --deny-warn --target native . && moon build --target native .
```

## Run the HTTP server on its own

```sh
cd server && moon build --deny-warn --target native && cd ..
# `_build/` belongs to the workspace, not to `server/`: the binary lands under the
# repository root even though the build ran one directory down.
./_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe \
  --http --db ./taskdesk.db --addr 127.0.0.1:8787
```

The first run on an empty database seeds three example tasks. They are seeded exactly once: deleting
them and restarting does not bring them back.

## Identities

All identities share the tenant `local`. The bearer token *is* the subject name.

| Token | Subject | Scopes |
| --- | --- | --- |
| `Bearer human-alice` | `human-alice` | `tasks:read`, `tasks:write` |
| `Bearer agent-bot` | `agent-bot` | `tasks:read`, `tasks:write` |
| `Bearer reader` | `reader` | `tasks:read` |
| `--stdio [--subject <name>]` | `agent-stdio` | `tasks:read`, `tasks:write` |

`--subject` must be 1 to 64 characters after trimming; anything else exits 2 before the database is
touched, because a longer subject cannot fit `TaskItem::updated_by`.

Replay receipts are scoped per `(tenant, subject, op_name, idempotency key)`, so reusing another
subject's key starts a fresh write rather than replaying theirs.

## HTTP surface

| Method & path | Op / purpose | Auth |
| --- | --- | --- |
| `GET /tasks?status=&q=` | `tasks_list` | `tasks:read` |
| `GET /tasks/{id}` | `tasks_get` | `tasks:read` |
| `POST /tasks` → 201 | `tasks_create`, needs `Idempotency-Key` | `tasks:write` |
| `PATCH /tasks/{id}` | `tasks_update`, needs `Idempotency-Key` | `tasks:write` |
| `DELETE /tasks/{id}?expected_revision=N` | `tasks_delete`, needs `Idempotency-Key` | `tasks:write` |
| `GET /events` | SSE change stream | `tasks:read` |
| `POST /mcp` | Streamable HTTP MCP | `tasks:read` / `tasks:write` per tool |
| `GET /ping` | liveness | public |
| `GET /openapi.json`, `GET /llms.txt` | discovery | public |

### Fields

`TaskItem` (every read and every successful write returns this shape):
`id`, `title`, `status` (`open` \| `in_progress` \| `blocked` \| `done`), `priority` (1–5),
`needs_review` (bool), `revision` (≥1), `updated_by`, `updated_at_ms` (epoch ms as a JSON number).

`tasks_create`: `title` (3–120, trimmed), `status` (default `open`), `priority` (default `3`),
`needs_review` (default `false`), `audit_note?` (`writeOnly`).

`tasks_update`: `id` (path), `expected_revision` (≥1), plus the full desired `title`, `status`,
`priority`, `needs_review`, and optional `audit_note?`.

`tasks_delete`: `id` (path), `expected_revision` (query).

`audit_note` is write-only. It is never written to the `tasks` table and never appears in any
response body or receipt payload.

### Faults

| Code | Status | When |
| --- | --- | --- |
| `task.not_found` | 404 | no such task id |
| `task.revision_conflict` | 409 | `expected_revision` does not match; the message carries the current revision |
| `task.validation` | 422 | `status=done` while `needs_review=true` |
| `task.storage_unavailable` | 503 | SQLite is unreachable |
| `idempotency.key_required` | 422 | a write arrived without `Idempotency-Key` |
| `idempotency.digest_mismatch` | 409 | the same key arrived with different arguments |

## `GET /events`

Server-Sent Events over the committed `change_log`, with a 15 s `:` keep-alive.

- Resume with the `Last-Event-ID` header (preferred) or a `?since=<seq>` query parameter. An empty
  header is not a cursor: it falls through to `?since=` rather than shadowing it.
- With neither — or with both empty — the stream starts at the current watermark and only reports
  what happens next. A client that has never connected has no gap to close.
- `event: changed`, `id: <seq>`, `data: {"seq","kind","task_id","revision","actor","created_at"}`
  where `kind` is `created` \| `updated` \| `deleted`.
- `event: resync`, `data: {"seq","reason"}` when the cursor is unusable (`cursor_invalid`,
  `cursor_ahead_of_log`) or more than 500 entries behind (`too_far_behind`). Reload with
  `GET /tasks` and resume from the event's `id`.
- `event: unavailable`, `data: {"code","message","hint"}` and no `id`, if the store cannot be opened
  after the 200 is already on the wire. Reconnect; the cursor you last received stays valid. The
  name avoids `error`, which `EventSource` reserves for transport failures.

Writes made by this process wake subscribers immediately. Writes made by an independent `--stdio`
process land in the same SQLite file and are picked up by a 250 ms watermark probe, so every
transport's writes reach every subscriber.

## The macOS desktop

```sh
bash scripts/run.sh                 # build everything, start a server, open TaskDesk.app
bash scripts/run.sh --smoke         # headless self-check (no window, no proxy)
bash scripts/run.sh --bundle-only   # build and ad-hoc sign the .app, run nothing
bash scripts/run.sh --url http://127.0.0.1:8787   # attach to a server already running
```

An interactive launch is wrapped as `_build/macos/TaskDesk.app`
(`dev.z23cc.taskdesk`) and ad-hoc signed, so the bundle keeps one code identity
across rebuilds and the keychain and accessibility grants a tester gives it
survive; `--smoke` runs the bare binary. The client takes `--url`, `--db`,
`--server-bin`, `--token` (default `human-alice`) and `--smoke`.

`run.sh` runs the app as a background child and traps `EXIT INT TERM HUP`, so a
Ctrl-C or a `kill` takes the server down with it. `exec`ing the app, or running
it in the foreground, leaves the server for launchd to adopt — bash runs no trap
while it waits on a foreground child.

`Copy STDIO MCP Cmd` in the top bar puts
`'<server_bin>' --stdio --db '<db_path>' --subject agent-stdio` on the clipboard,
which is exactly the command an external agent needs to join the same database.
Both arguments are POSIX single-quoted, unconditionally: the line is pasted into
a shell, so a space in a path would otherwise make `--db` name a different file.

`--url` is normalized once, at the CLI boundary: the REST transport, the change
stream and the `IntentScope` all join paths by concatenation, so a trailing
slash would ask for `//tasks` and `//events` and file receipts under a second
spelling of one server.

Both columns clip and scroll. A node scrolls here when it clips *and* its content
is larger than its box, so the panes are given an explicit height from the live
window size — a percentage height does not clamp a flex item to its parent, and
the columns simply grew past the bottom of the window instead.

The window polls on a 16 ms capped wait while the change stream is live or waiting to
reconnect. SSE bytes arrive on a background thread and cannot wake the UI as OS input
would, so the wait has to be capped; `WindowSource` still requests a frame only when
something changed, so an idle stream costs a queue check and no rendering.

## The TSX slice

`clients/tsx/` compiles `src/TaskDeskSlice.tsx` once with NativeBit's `nb-tsx`
and runs the same bundle on two hosts: `taskdesk_tsx.exe` embeds QuickJS-NG on
macOS, and the browser runs it next to `taskdesk_tsx.wasm`. Form fields go
through op_binding, so conflicts, lost replies and the write-only audit note
behave as in the desktop. Building needs Bun 1.4.5 or later.

```sh
bash ../nativebit/js_runtime/quickjs/build.sh   # once: the QuickJS-NG archive
bash clients/tsx/build_release.sh               # check the bundle, build both hosts, size budgets
bash clients/tsx/run_macos.sh                   # macOS window with its own server
TASKDESK_TOKEN=human-alice node clients/tsx/serve_web.mjs --upstream 127.0.0.1:8787
```

`serve_web.mjs` serves the Web page on loopback and proxies the API to a
running server. The token stays in the `Authorization` header and is never put
in a URL.

## Verify

Run these commands from the repository root. The server suite adds Guard Malloc
on macOS. The desktop suite and preview packaging require macOS.

```sh
bash scripts/pre_merge_check.sh --test "python3 scripts/verify_e2e.py"
python3 scripts/verify_e2e.py
python3 scripts/verify_desktop_e2e.py
node clients/tsx/verify_b3_e2e.mjs
bash scripts/package_macos_preview.sh --verify
```

`scripts/pre_merge_check.sh` runs `moon fmt` on the packages of the selected modules and fails if any file under them changed, `.mbt` or `moon.pkg`, or if a formatter input differs from the git index (stage the formatted files); sibling checkouts named in `moon.work` are compared before and after, so the check fails rather than writing them. It prints any `moon info` change, runs `moon check --deny-warn` on the selected modules (`--module spec|server|tsx|desktop`; default: `spec` and `server`, plus `tsx` on macOS when `../nativebit` is present — pass `--module desktop` to include `desktop/`), and runs each `--test` command with `bash -eo pipefail -c`.

Packaging writes `_build/dist/TaskDesk-macOS-Preview/` and
`_build/dist/TaskDesk-macOS-Preview.zip`. With `--verify`, it extracts the ZIP
under `/tmp`, verifies the ad-hoc signature, probes `/ping` and `/tasks` on the
bundled server and runs the bundled desktop's headless smoke test. [CI](.github/workflows/ci.yml)
also checks and tests the shared spec on native, JavaScript and Wasm GC and builds
the native server on Ubuntu and macOS.
