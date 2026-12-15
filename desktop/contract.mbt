// Contract plumbing: the five shared `z23cc/taskdesk_api_spec` OpSpecs frozen
// into `op_binding` contracts and routes, plus the pure projections the view and
// the smoke run both read. Nothing here touches the window or the network, so
// every rule below is checked by a plain unit test.

///|
/// Host-supplied catalog revision. `OpSpec` carries no revision of its own, and
/// a frozen intent records this one, so bumping it invalidates in-flight keys.
const CONTRACT_REV : String = "taskdesk-desktop-1"

///|
/// The server answers an optimistic-lock miss with `task.revision_conflict`.
/// `OpContract::of_spec` defaults to the bare `revision_conflict`, which would
/// never match, and the session would settle a 409 as a plain `Rejected` with no
/// conflict banner. `idempotency.digest_mismatch` is deliberately *not* listed:
/// it is also a 409, but it means the key was bound to other arguments, which
/// settles on its own path.
fn conflict_codes() -> Array[String] {
  ["task.revision_conflict"]
}

///|
/// The four task fields a human edits. `/id` and `/expected_revision` are bound
/// from context, and `/audit_note` is write-only, so neither belongs in a server
/// snapshot or a refresh.
fn editable_pointers() -> Array[String] {
  ["/title", "/status", "/priority", "/needs_review"]
}

///|
/// Write-only audit input. Never persisted, never echoed, never snapshotted.
const AUDIT_POINTER : String = "/audit_note"

///|
/// One task as the list and the cards show it.
#derive(Eq, Debug)
struct TaskSummary {
  id : String
  title : String
  status : String
  priority : Int32
  needs_review : Bool
  revision : Int32
  updated_by : String
}

///|
/// `revision` as the optimistic-lock baseline `DraftState` keeps. Numbers arrive
/// as JSON numbers, so they are spelled back without a `.0` tail.
fn extract_revision(json : @json.Json) -> String? {
  guard json is Object(fields) else { return None }
  match fields.get("revision") {
    Some(Number(n, ..)) => Some(n.to_int().to_string())
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
/// The same four fields taken from an already-parsed task.
///
/// `editable_fields` is the reference spelling; a unit test pins the two
/// together, so seeding a form from the list and refreshing it from a payload
/// can never disagree about how `/priority` or `/needs_review` is written.
fn summary_fields(task : TaskSummary) -> Map[String, @ob.FieldDraft] {
  {
    "/title": RawText(task.title),
    "/status": RawText(task.status),
    "/priority": RawText(task.priority.to_string()),
    "/needs_review": Bool(task.needs_review),
  }
}

///|
/// The authoritative server state behind a 409, for the conflict banner.
fn server_snapshot_of(task : TaskSummary) -> @ob.ServerSnapshot {
  @ob.ServerSnapshot::new(
    revision=task.revision.to_string(),
    values=summary_fields(task),
  )
}

///|
fn parse_task_item(json : @json.Json) -> TaskSummary? {
  guard json is Object(fields) else { return None }
  guard fields.get("id") is Some(String(id)) else { return None }
  guard fields.get("title") is Some(String(title)) else { return None }
  let status = match fields.get("status") {
    Some(String(s)) => s
    _ => "open"
  }
  let priority = match fields.get("priority") {
    Some(Number(n, ..)) => n.to_int()
    _ => 3
  }
  let needs_review = fields.get("needs_review") is Some(True)
  let revision = match fields.get("revision") {
    Some(Number(n, ..)) => n.to_int()
    _ => 1
  }
  let updated_by = match fields.get("updated_by") {
    Some(String(s)) => s
    _ => ""
  }
  Some({ id, title, status, priority, needs_review, revision, updated_by, })
}

///|
/// Tasks from a `tasks_list` payload, ordered by priority then id so the list
/// does not reshuffle when two tasks share a priority.
fn parse_task_list(json : @json.Json) -> Array[TaskSummary] {
  let out : Array[TaskSummary] = []
  guard json is Object(fields) else { return out }
  guard fields.get("items") is Some(Array(items)) else { return out }
  for item in items {
    if parse_task_item(item) is Some(task) {
      out.push(task)
    }
  }
  out.sort_by((a, b) => {
    if a.priority == b.priority {
      a.id.compare(b.id)
    } else {
      a.priority.compare(b.priority)
    }
  })
  out
}

///|
fn find_task(tasks : Array[TaskSummary], id : String) -> TaskSummary? {
  for task in tasks {
    if task.id == id {
      return Some(task)
    }
  }
  None
}

///|
/// Local list filtering. Kept client-side on purpose: routing the search box
/// through `tasks_list` would mint one `ResourceCache` key per keystroke, and
/// every one of them would then have to be refreshed on an SSE change.
fn filter_tasks(
  tasks : Array[TaskSummary],
  query : String,
  status : String,
) -> Array[TaskSummary] {
  let needle = query.trim().to_lower()
  let out : Array[TaskSummary] = []
  for task in tasks {
    if status != "all" && task.status != status {
      continue
    }
    if needle != "" &&
      !task.title.to_lower().contains(needle) &&
      !task.id.to_lower().contains(needle) {
      continue
    }
    out.push(task)
  }
  out
}

///|
fn task_update_contract() -> @ob.OpContract {
  @ob.OpContract::of_spec(
    @td_spec.tasks_update_spec(),
    contract_rev=CONTRACT_REV,
    revision_pointer="/expected_revision",
    conflict_codes=conflict_codes(),
  )
}

///|
fn task_create_contract() -> @ob.OpContract {
  @ob.OpContract::of_spec(
    @td_spec.tasks_create_spec(),
    contract_rev=CONTRACT_REV,
    conflict_codes=conflict_codes(),
  )
}

///|
fn task_delete_contract() -> @ob.OpContract {
  @ob.OpContract::of_spec(
    @td_spec.tasks_delete_spec(),
    contract_rev=CONTRACT_REV,
    revision_pointer="/expected_revision",
    conflict_codes=conflict_codes(),
  )
}

///|
/// Register all five operations on `driver`.
///
/// `tasks_list` and `tasks_get` are read routes the driver projects itself;
/// `tasks_get` is the first entry in `tasks_update`'s `reconcile_ops`, so it has
/// to be routable before a frozen intent can be reconciled.
fn register_routes(driver : @ob.BindingDriver) -> Unit {
  if @ob.OpRoute::of_spec(
      @td_spec.tasks_update_spec(),
      revision_of=extract_revision,
    )
    is Some(route) {
    driver.register(route)
  }
  if @ob.OpRoute::of_spec(
      @td_spec.tasks_create_spec(),
      revision_of=extract_revision,
    )
    is Some(route) {
    driver.register(route)
  }
  if @ob.OpRoute::of_spec(@td_spec.tasks_delete_spec()) is Some(route) {
    driver.register(route)
  }
  if @ob.OpRoute::of_spec(@td_spec.tasks_list_spec()) is Some(route) {
    driver.register(route)
  }
  if @ob.OpRoute::of_spec(
      @td_spec.tasks_get_spec(),
      revision_of=extract_revision,
    )
    is Some(route) {
    driver.register(route)
  }
}

///|
/// The exact command line an external agent pastes into Claude or Codex to mount
/// this same database over STDIO MCP. Pure so the copy button and its test agree
/// on one spelling.
/// Wrap one argument so a POSIX shell reads it back verbatim.
///
/// The command this builds is copied to the clipboard for a human to paste into
/// a shell, so a path is shell *source*, not data: a space splits it into two
/// arguments and a `;` or a backtick runs whatever follows. Single quotes
/// suppress every expansion a shell performs, which leaves exactly one character
/// to handle -- the single quote itself, which cannot appear inside the
/// quoting. `'\''` closes the string, emits an escaped quote and reopens it.
///
/// Applied unconditionally: quoting only when a path "looks dangerous" means the
/// rule is a guess about shell grammar rather than a property of the output.
fn posix_quote(value : String) -> String {
  let out = StringBuilder()
  out.write_char('\'')
  for ch in value {
    if ch == '\'' {
      out.write_string("'\\''")
    } else {
      out.write_char(ch)
    }
  }
  out.write_char('\'')
  out.to_string()
}

///|
fn stdio_mcp_command(server_bin : String, db_path : String) -> String {
  "\{posix_quote(server_bin)} --stdio --db \{posix_quote(db_path)} --subject agent-stdio"
}

///|
/// Strip trailing slashes off the service origin.
///
/// Every path this client sends already starts with `/`, and both the REST
/// transport and the SSE link join by plain concatenation, so a `--url` with a
/// trailing slash would produce `//tasks` and `//events` -- a 404 on every read
/// and a reconnect loop on the stream. Normalized once here, at the CLI
/// boundary, because the origin is also the `IntentScope`'s `service_origin`:
/// normalizing it further in would file receipts under two different scopes for
/// what is one server.
fn normalize_base_url(raw : String) -> String {
  let chars : Array[Char] = []
  for ch in raw {
    chars.push(ch)
  }
  let mut end = chars.length()
  while end > 0 && chars[end - 1] == '/' {
    end -= 1
  }
  let out = StringBuilder()
  for i in 0..<end {
    out.write_char(chars[i])
  }
  out.to_string()
}

///|
/// Status filter buttons, as (label, value) pairs.
fn status_filters() -> Array[(String, String)] {
  [
    ("All", "all"),
    ("Open", "open"),
    ("In Progress", "in_progress"),
    ("Blocked", "blocked"),
    ("Done", "done"),
  ]
}
