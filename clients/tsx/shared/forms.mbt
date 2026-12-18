// `op_binding/runtime_bridge::RuntimeBridge` behind
// `nativebit/runtime_abi::FormPort`.
//
// The port ids `RuntimeHost` sees are slots of this adapter, not bridge
// handles: script opens its one `tasks_update` form at mount, with an empty
// seed, and selecting a task later retargets the slot to a fresh bridge form
// seeded from that task. The slot id `RuntimeHost` holds never changes, so
// its bound widgets simply reload from the new draft.

///|
priv struct Slot {
  op_name : String
  mut bridge_h : Int32
  mut task_id : String
  mut orphaned : Bool
  validation_messages : Map[String, String]
  mut server_validation : Bool
}

///|
pub struct TaskForms {
  priv bridge : @runtime_bridge.RuntimeBridge
  priv slots : Map[Int32, Slot]
  priv local_queries : Map[Int32, String]
  priv mut search_form : Int32
  priv mut next_id : Int32
  priv clock : () -> UInt64
}

///|
/// Wraps `bridge`, which must already hold the five TaskDesk operations
/// (`register_taskdesk_ops`). `clock` is the millisecond clock the bridge's
/// retry and reconciliation timing reads.
pub fn TaskForms::new(
  bridge : @runtime_bridge.RuntimeBridge,
  clock~ : () -> UInt64,
) -> TaskForms {
  {
    bridge,
    slots: Map([]),
    local_queries: Map([]),
    search_form: 0,
    next_id: 1,
    clock,
  }
}

///|
const PALETTE_OP = "command_palette"

///|
const PALETTE_QUERY = "/query"

///|
const SEARCH_OP = "task_search"

///|
fn is_local_form(op : String) -> Bool {
  op == PALETTE_OP || op == SEARCH_OP
}

///|
fn TaskForms::search(self : TaskForms) -> String {
  self.local_queries.get(self.search_form).unwrap_or("")
}

///|
pub fn TaskForms::reset_palette_query(self : TaskForms) -> Unit {
  for id in self.local_queries.keys().collect() {
    if id != self.search_form {
      self.local_queries[id] = ""
    }
  }
}

///|
fn TaskForms::next_form_id(self : TaskForms) -> Int32 {
  let id = self.next_id
  self.next_id = id + 1
  id
}

///|
pub fn TaskForms::bridge(self : TaskForms) -> @runtime_bridge.RuntimeBridge {
  self.bridge
}

///|
fn TaskForms::bridge_h(self : TaskForms, form : Int32) -> Int32 {
  match self.slots.get(form) {
    Some(slot) => slot.bridge_h
    None => @runtime_abi.ERR_STALE_HANDLE
  }
}

///|
/// The task the slot `form` edits, `""` before one was selected.
pub fn TaskForms::task_of(self : TaskForms, form : Int32) -> String {
  match self.slots.get(form) {
    Some(slot) => slot.task_id
    None => ""
  }
}

///|
/// The slots open for `op_name`, oldest first.
pub fn TaskForms::open_slots(
  self : TaskForms,
  op_name : String,
) -> Array[Int32] {
  let out = []
  for id, slot in self.slots {
    if slot.op_name == op_name {
      out.push(id)
    }
  }
  out.sort()
  out
}

///|
/// The persistence-safe draft snapshot of slot `form`.
pub fn TaskForms::persistable_snapshot(self : TaskForms, form : Int32) -> Json? {
  self.bridge.persistable_snapshot(self.bridge_h(form))
}

///|
/// Points slot `form` at `row`: a fresh bridge form seeded with the task's
/// readable fields and based on its revision. Refused (`false`) while a write
/// of the slot is in flight or frozen, so no intent is ever orphaned; a dirty
/// draft of the previous task is discarded, since picking another task is an
/// explicit user choice.
pub fn TaskForms::retarget(
  self : TaskForms,
  form : Int32,
  row : TaskRow,
) -> Bool {
  guard self.slots.get(form) is Some(slot) else { return false }
  if self.pinned(form) {
    return false
  }
  let next = self.bridge.open_form(
    slot.op_name,
    row.revision.to_string(),
    if slot.op_name == DELETE_OP {
      delete_seed(row)
    } else {
      edit_seed(row)
    },
  )
  guard next > 0 else { return false }
  self.bridge.close_form(slot.bridge_h) |> ignore
  slot.bridge_h = next
  slot.validation_messages.clear()
  slot.server_validation = false
  slot.task_id = row.id
  slot.orphaned = false
  true
}

///|
fn TaskForms::reset_committed_create(
  self : TaskForms,
  form : Int32,
  intent_id : UInt64,
) -> Bool {
  guard self.slots.get(form) is Some(slot) &&
    slot.op_name == CREATE_OP &&
    self.bridge.is_committed_draft(slot.bridge_h, intent_id) else {
    return false
  }
  let next = self.bridge.open_form(CREATE_OP, "", create_seed())
  guard next > 0 else { return false }
  self.bridge.close_form(slot.bridge_h) |> ignore
  slot.bridge_h = next
  slot.validation_messages.clear()
  slot.server_validation = false
  true
}

///|
fn TaskForms::submit_result(
  self : TaskForms,
  form : Int32,
) -> @runtime_bridge.BridgeSubmitResult? {
  self.bridge.submit_result(self.bridge_h(form))
}

///|
fn TaskForms::write_block(self : TaskForms) -> String? {
  for _, slot in self.slots {
    guard self.bridge.form_status(slot.bridge_h) is Some(status) else {
      continue
    }
    let label = match slot.op_name {
      CREATE_OP => "Create task"
      DELETE_OP => "Delete task"
      _ => "Save task"
    }
    if status.has_frozen {
      return Some(label + " is frozen. Resolve it first.")
    }
    if status.in_flight {
      return Some(label + " is in flight. Wait for it to finish.")
    }
  }
  None
}

///|
/// Points slot `form` at no task: a fresh bridge form with an empty seed, as
/// script opened it, which refuses to submit. Refused (`false`) while a write
/// of the slot is in flight or frozen and, with `keep_draft`, while the draft
/// holds edits, a secret or a conflict.
pub fn TaskForms::clear(
  self : TaskForms,
  form : Int32,
  keep_draft~ : Bool,
) -> Bool {
  guard self.slots.get(form) is Some(slot) else { return false }
  // A slot on no task takes no edits, so it has nothing to lose.
  if slot.task_id == "" {
    return true
  }
  if self.pinned(form) {
    return false
  }
  if keep_draft &&
    self.bridge.form_status(slot.bridge_h) is Some(st) &&
    (st.dirty || st.secret_has_value || st.has_conflict) {
    return false
  }
  let next = self.bridge.open_form(slot.op_name, "", "{}")
  guard next > 0 else { return false }
  self.bridge.close_form(slot.bridge_h) |> ignore
  slot.bridge_h = next
  slot.validation_messages.clear()
  slot.server_validation = false
  slot.task_id = ""
  slot.orphaned = false
  true
}

///|
/// Whether slot `form` has a write on the wire or frozen. Such a slot stays on
/// its task until the write settles, so the selection must stay there too.
pub fn TaskForms::pinned(self : TaskForms, form : Int32) -> Bool {
  self.bridge.form_status(self.bridge_h(form)) is Some(st) &&
  (st.in_flight || st.has_frozen)
}

///|
/// Whether slot `form` has a write on the wire.
pub fn TaskForms::in_flight(self : TaskForms, form : Int32) -> Bool {
  self.bridge.form_status(self.bridge_h(form)) is Some(st) && st.in_flight
}

///|
/// Reloads slot `form` from `row`, a newer list read of the task it edits.
/// Only an untouched, settled draft is reloaded: not dirty, nothing in
/// flight, no conflict or frozen write. A row older than the draft's base
/// (a list read that raced the form's own save) never rolls it back. Returns
/// `true` when the slot was reloaded.
pub fn TaskForms::refresh(
  self : TaskForms,
  form : Int32,
  row : TaskRow,
) -> Bool {
  guard self.slots.get(form) is Some(slot) && slot.task_id == row.id else {
    return false
  }
  guard self.bridge.form_status(slot.bridge_h) is Some(st) &&
    !st.dirty &&
    !st.secret_has_value &&
    !st.in_flight &&
    !st.has_conflict &&
    !st.has_frozen else {
    return false
  }
  let base = match self.bridge.read_field(slot.bridge_h, "/expected_revision") {
    Some(text) =>
      match @transport.parse_body(text) {
        Parsed(Number(n, ..)) => Some(n.to_int())
        _ => None
      }
    None => None
  }
  match base {
    Some(base) if row.revision < base => return false
    Some(base) if row.revision == base && self.shows(slot.bridge_h, row) =>
      return false
    _ => ()
  }
  self.retarget(form, row)
}

///|
/// Whether bridge form `form_h` holds exactly `row`'s readable fields.
fn TaskForms::shows(self : TaskForms, form_h : Int32, row : TaskRow) -> Bool {
  let read = (pointer : String) => self.bridge.read_field(form_h, pointer)
  read("/title") == Some(row.title) &&
  read("/status") == Some(row.status) &&
  read("/priority") == Some(row.priority.to_string()) &&
  read("/needs_review") == Some(row.needs_review.to_string())
}

///|
/// Advances the bridge's transport by up to `budget` completions. Returns how
/// many it took. `pump` takes at most one completion per call.
pub fn TaskForms::pump(
  self : TaskForms,
  transport : &@transport.HttpTransport,
  budget~ : Int32 = 8,
) -> Unit {
  let observed : &@transport.HttpTransport = ValidationTransport::{
    forms: self,
    transport,
  }
  for _ in 0..<budget {
    self.bridge.pump(observed, (self.clock)())
  }
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn pointer_kind(
  self,
  op_name,
  pointer,
) {
  if is_local_form(op_name) {
    return if pointer == PALETTE_QUERY { Readable } else { Unknown }
  }
  match self.bridge.op_pointer_kind(op_name, pointer) {
    1 => Readable
    2 => WriteOnly
    _ => Unknown
  }
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn open_form(
  self,
  op_name,
  base_revision,
  seed,
) {
  if is_local_form(op_name) {
    let id = self.next_form_id()
    self.local_queries[id] = ""
    if op_name == SEARCH_OP {
      self.search_form = id
    }
    return id
  }
  let seed = if op_name == CREATE_OP &&
    seed is Object(fields) &&
    fields.is_empty() {
    create_seed()
  } else {
    seed.stringify()
  }
  let h = self.bridge.open_form(op_name, base_revision, seed)
  if h <= 0 {
    return if h == 0 { @runtime_abi.ERR_INVALID_ARG } else { h }
  }
  let id = self.next_form_id()
  self.slots[id] = {
    op_name,
    bridge_h: h,
    task_id: "",
    orphaned: false,
    validation_messages: Map([]),
    server_validation: false,
  }
  id
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn close_form(self, form) {
  if self.local_queries.contains(form) {
    self.local_queries.remove(form)
    if form == self.search_form {
      self.search_form = 0
    }
    return @runtime_abi.OK
  }
  guard self.slots.get(form) is Some(slot) else {
    return @runtime_abi.ERR_STALE_HANDLE
  }
  self.slots.remove(form)
  self.bridge.close_form(slot.bridge_h)
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn read_field(
  self,
  form,
  pointer,
) {
  if self.local_queries.get(form) is Some(query) {
    return if pointer == PALETTE_QUERY { query } else { "" }
  }
  self.bridge.read_field(self.bridge_h(form), pointer).unwrap_or("")
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn write_field(
  self,
  form,
  pointer,
  value,
) {
  if self.local_queries.contains(form) {
    if pointer == PALETTE_QUERY {
      self.local_queries[form] = value
    }
    return
  }
  // A slot on no task takes no edits: its draft stays clean, and the next
  // form sync puts the widget back.
  guard self.slots.get(form) is Some(slot) &&
    (slot.task_id != "" || slot.op_name == CREATE_OP) else {
    return
  }
  if pointer == "/needs_review" &&
    (slot.op_name == EDIT_OP || slot.op_name == CREATE_OP) {
    self.bridge.apply_bool_edit(slot.bridge_h, pointer, value == "true")
    |> ignore
  } else {
    self.bridge.apply_text_edit(slot.bridge_h, pointer, value) |> ignore
  }
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn write_secret(
  self,
  form,
  pointer,
  value,
) {
  guard self.slots.get(form) is Some(slot) &&
    (slot.task_id != "" || slot.op_name == CREATE_OP) else {
    return
  }
  // The plaintext exists only inside this closure, on its way into the
  // bridge's isolated secret store.
  value.with_plaintext(text => {
    self.bridge.apply_write_only_edit(slot.bridge_h, pointer, text) |> ignore
  })
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn submit_form(self, form) {
  if self.local_queries.contains(form) {
    return @runtime_abi.ERR_INVALID_ARG
  }
  guard self.slots.get(form) is Some(slot) else {
    return @runtime_abi.ERR_STALE_HANDLE
  }
  // A slot on no task (before the first selection, or cleared by a row with
  // no task) has nothing to save: pressing Save is a no-op, not a failure.
  guard slot.task_id != "" || slot.op_name == CREATE_OP else {
    return @runtime_abi.OK
  }
  guard !slot.orphaned && self.write_block() is None else {
    return @runtime_abi.OK
  }
  slot.validation_messages.clear()
  slot.server_validation = false
  self.bridge.submit_form(slot.bridge_h, (self.clock)())
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn resolve_conflict(
  self,
  form,
  action_code,
) {
  self.bridge.resolve_conflict(self.bridge_h(form), action_code, (self.clock)())
}

///|
/// The submit gate allows only one active write across the slots.
fn TaskForms::frozen_write(
  self : TaskForms,
) -> (Int32, @runtime_bridge.BridgeFrozenKind)? {
  for _, slot in self.slots {
    if self.bridge.form_status(slot.bridge_h) is Some(st) &&
      st.has_frozen &&
      self.bridge.draft_metadata(slot.bridge_h)
      is Some({ frozen_kind: Some(kind), .. }) {
      return Some((st.frozen_intent_h, kind))
    }
  }
  None
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn resolve_frozen(
  self,
  intent,
  action_code,
) {
  if action_code == 1 &&
    self.frozen_write() is Some((id, KeyCollision)) &&
    id == intent {
    return @runtime_abi.ERR_WRITE_GATE_CLOSED
  }
  self.bridge.resolve_frozen(intent, action_code, (self.clock)())
}

///|
pub impl @runtime_abi.FormPort for TaskForms with fn status(self, form) {
  guard self.bridge.form_status(self.bridge_h(form)) is Some(st) else {
    return @runtime_abi.FormStatus::idle()
  }
  {
    dirty: st.dirty,
    in_flight: st.in_flight,
    has_conflict: st.has_conflict,
    // The bridge reports "none" as `0`; `runtime_abi` as a negative id.
    frozen_intent: if st.has_frozen && st.frozen_intent_h > 0 {
      st.frozen_intent_h
    } else {
      -1
    },
    frozen_key: st.frozen_key_masked,
    field_errors: st.field_errors,
    secret_has_value: st.secret_has_value,
    reconcile_revision: st.reconcile_revision,
    reconcile_error: st.reconcile_error,
  }
}

///|
pub fn TaskForms::conflict_snapshot_pointers(
  self : TaskForms,
  form : Int32,
) -> Array[String]? {
  self.bridge.conflict_snapshot_pointers(self.bridge_h(form))
}
