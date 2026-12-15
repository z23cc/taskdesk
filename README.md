# TaskDesk

A human + agent task desk built on [WebBit](https://github.com/z23cc/webbit) 0.5: one SQLite file,
one contract, four ways in — REST, Streamable HTTP MCP, STDIO MCP, and a cross-process SSE change
stream.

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
└── scripts/           # run.sh, verify_e2e.py, verify_desktop_e2e.py, drop_proxy.py
```

`desktop/` is a separate module with its own workspace so the root workspace stays
`spec` + `server`. Build it from `desktop/`, always scoped to the current package, so a
sibling checkout is never written to:

```sh
cd desktop && moon check --deny-warn --target native . && moon build --target native .
```

## Run it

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

## Connecting an external agent

Streamable HTTP, for a client that can send a bearer token:

```json
{ "url": "http://127.0.0.1:8787/mcp", "headers": { "Authorization": "Bearer agent-bot" } }
```

STDIO, for Claude Desktop / Codex style configuration:

```json
{
  "mcpServers": {
    "taskdesk": {
      "command": "/absolute/path/to/_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe",
      "args": ["--stdio", "--db", "/absolute/path/to/taskdesk.db"]
    }
  }
}
```

Point it at the same `--db` file the HTTP server uses; both processes write through WAL with
`busy_timeout=5000` and a `BEGIN IMMEDIATE` transaction per write.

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

## Verify

```sh
cd spec   && moon check --deny-warn --target native   && moon test --deny-warn --target native
          && moon check --deny-warn --target js       && moon test --deny-warn --target js
          && moon check --deny-warn --target wasm-gc  && moon test --deny-warn --target wasm-gc
cd server && moon check --deny-warn --target native   && moon test --deny-warn --target native
          && moon build --deny-warn --target native
# `moon info` and `moon fmt` are scoped to `.`: unscoped they walk every workspace
# member, which would reformat and rewrite `pkg.generated.mbti` in the sibling
# `op_binding` and `nativebit` checkouts.
cd desktop && moon info . && moon fmt . && moon check --deny-warn --target native .
          && moon test --target native . && moon build --target native .
python3 scripts/verify_e2e.py           # standard library only, no third-party packages
python3 scripts/verify_desktop_e2e.py   # the desktop's 11 checks, real processes throughout
```
