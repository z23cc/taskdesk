// The five shared `z23cc/taskdesk_api_spec` operations as `op_binding`
// contracts and routes, and the task rows the `VirtualList` shows.

///|
/// Host-supplied catalog revision. A frozen intent records it, so bumping it
/// invalidates keys minted by an older build.
pub const CONTRACT_REV : String = "taskdesk-tsx-1"

///|
/// The operation the slice's managed form edits.
pub const EDIT_OP : String = "tasks_update"

///|
const CREATE_OP = "tasks_create"

///|
const DELETE_OP = "tasks_delete"

///|
fn create_seed() -> String {
  let seed =
    #|{"title":"","status":"open","priority":3,"needs_review":false}
  seed
}

///|
fn delete_seed(row : TaskRow) -> String {
  Json::object({ "id": Json::string(row.id) }).stringify()
}

///|
fn filter_tasks(
  rows : Array[TaskRow],
  query : String,
  status : String,
) -> Array[TaskRow] {
  let needle = query.trim().to_lower()
  rows.filter(row => {
    (status == "all" || row.status == status) &&
    (
      needle == "" ||
      row.title.to_lower().contains(needle) ||
      row.id.to_lower().contains(needle)
    )
  })
}

///|
fn shell_quote(value : String) -> String {
  "'" + value.replace_all(old="'", new="'\\''") + "'"
}

///|
fn stdio_mcp_command(server : String, db : String) -> String? {
  guard server != "" && db != "" else { return None }
  Some(
    shell_quote(server) +
    " --stdio --db " +
    shell_quote(db) +
    " --subject agent-stdio",
  )
}

///|
/// The contract's `writeOnly` field names. No row template may bind one, and
/// no seed may carry one.
pub fn write_only_fields() -> Array[String] {
  ["audit_note"]
}

///|
/// The server answers an optimistic-lock miss with `task.revision_conflict`;
/// without it a 409 would settle as a plain rejection with no conflict.
fn conflict_codes() -> Array[String] {
  ["task.revision_conflict"]
}

///|
/// `revision` as the optimistic-lock baseline. Numbers arrive as JSON numbers,
/// so they are spelled back without a `.0` tail.
fn extract_revision(json : Json) -> String? {
  guard json is Object(fields) else { return None }
  match fields.get("revision") {
    Some(Number(n, ..)) => Some(n.to_int().to_string())
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
/// Registers all five operations on `bridge`: the three writes with their
/// revision pointer and conflict code, and the two reads their reconciliation
/// hints name. Returns `0`, or the first refusal.
pub fn register_taskdesk_ops(bridge : @runtime_bridge.RuntimeBridge) -> Int32 {
  let ops : Array[(@headless.OpContract, @transport.OpRoute?)] = [
    (
      @headless.OpContract::of_spec(
        @td_spec.tasks_list_spec(),
        contract_rev=CONTRACT_REV,
      ),
      @transport.OpRoute::of_spec(@td_spec.tasks_list_spec()),
    ),
    (
      @headless.OpContract::of_spec(
        @td_spec.tasks_get_spec(),
        contract_rev=CONTRACT_REV,
      ),
      @transport.OpRoute::of_spec(
        @td_spec.tasks_get_spec(),
        revision_of=extract_revision,
      ),
    ),
    (
      @headless.OpContract::of_spec(
        @td_spec.tasks_create_spec(),
        contract_rev=CONTRACT_REV,
        conflict_codes=conflict_codes(),
      ),
      @transport.OpRoute::of_spec(
        @td_spec.tasks_create_spec(),
        revision_of=extract_revision,
      ),
    ),
    (
      @headless.OpContract::of_spec(
        @td_spec.tasks_update_spec(),
        contract_rev=CONTRACT_REV,
        revision_pointer="/expected_revision",
        conflict_codes=conflict_codes(),
      ),
      @transport.OpRoute::of_spec(
        @td_spec.tasks_update_spec(),
        revision_of=extract_revision,
      ),
    ),
    (
      @headless.OpContract::of_spec(
        @td_spec.tasks_delete_spec(),
        contract_rev=CONTRACT_REV,
        revision_pointer="/expected_revision",
        conflict_codes=conflict_codes(),
      ),
      @transport.OpRoute::of_spec(@td_spec.tasks_delete_spec()),
    ),
  ]
  for entry in ops {
    let (contract, route) = entry
    guard route is Some(route) else {
      return @runtime_abi.ERR_CONTRACT_MISMATCH
    }
    let rc = bridge.register_op(contract, route)
    if rc != 0 {
      return rc
    }
  }
  0
}

///|
/// One task as the list shows it and the edit form is seeded from.
#derive(Eq, Debug)
pub(all) struct TaskRow {
  id : String
  title : String
  status : String
  priority : Int32
  needs_review : Bool
  revision : Int32
  updated_by : String
}

///|
fn parse_task_item(json : Json) -> TaskRow? {
  guard json is Object(fields) &&
    fields.get("id") is Some(String(id)) &&
    fields.get("title") is Some(String(title)) else {
    return None
  }
  let status = match fields.get("status") {
    Some(String(s)) => s
    _ => "open"
  }
  let priority = match fields.get("priority") {
    Some(Number(n, ..)) => n.to_int()
    _ => 3
  }
  let revision = match fields.get("revision") {
    Some(Number(n, ..)) => n.to_int()
    _ => 1
  }
  let updated_by = match fields.get("updated_by") {
    Some(String(s)) => s
    _ => ""
  }
  Some({
    id,
    title,
    status,
    priority,
    needs_review: fields.get("needs_review") is Some(True),
    revision,
    updated_by,
  })
}

///|
/// The tasks of a `tasks_list` reply, in the server's order (priority, then
/// id). Malformed items are skipped.
pub fn parse_task_list(json : Json) -> Array[TaskRow] {
  guard json is Object(fields) && fields.get("items") is Some(Array(items)) else {
    return []
  }
  items.filter_map(parse_task_item)
}

///|
/// The `nb_rt_vlist_set_rows_json` payload: each row keyed by its task id,
/// carrying only the readable fields the row template binds.
pub fn rows_json(rows : Array[TaskRow]) -> String {
  Json::array(
    rows.map(row => {
      Json::object({
        "id": Json::string(row.id),
        "title": Json::string(row.title),
        "status": Json::string(row.status),
        "priority": Json::number(row.priority.to_double()),
        "needs_review": Json::boolean(row.needs_review),
      })
    }),
  ).stringify()
}

///|
/// The `tasks_update` seed of a task: its readable fields and `/id`. The
/// revision travels separately as the form's base revision.
pub fn edit_seed(row : TaskRow) -> String {
  Json::object({
    "id": Json::string(row.id),
    "title": Json::string(row.title),
    "status": Json::string(row.status),
    "priority": Json::number(row.priority.to_double()),
    "needs_review": Json::boolean(row.needs_review),
  }).stringify()
}
