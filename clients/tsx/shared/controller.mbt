// The controller both hosts drive around one `RuntimeHost`.
//
// The bundle has no I/O and no host-to-script channel, so everything that
// comes from the server reaches the scene here, natively: `tasks_list` rows
// go straight into the `VirtualList`, the live-link banner is a host-owned
// text node, and a selected row retargets the managed form. A change event
// refreshes the list and the banner only; it never touches a draft, so a
// composing or dirty field is never overwritten.

///|
/// Scene key of the host-owned banner (`"td_bannr"`).
const BANNER_KEY_LO : Int32 = 0x6E6E6162

///|
const BANNER_KEY_HI : Int32 = 0x72746474

///|
/// The row template of the task list `TaskDeskSlice.tsx` mounts.
pub const LIST_TEMPLATE : String = "task_row"

///|
/// What the pane title reads before anything is selected; script mounts it
/// with this text.
const PANE_TITLE_NONE : String = "Select a task"

///|
pub struct SliceController {
  priv host : @runtime_abi.RuntimeHost
  priv forms : TaskForms
  priv feed : TaskListFeed
  priv shell : ShellState
  priv mut list_h : Int32
  priv mut banner_h : Int32
  priv mut banner : String
  /// The detail pane's title node, whose text this controller owns.
  priv mut title_h : Int32
  priv mut title : String
  priv mut stress : Bool
  /// The list must be given the rows again: they changed, or script reset it.
  priv mut rows_owed : Bool
  priv mut selected : String
  priv mut link : String
  priv mut change_events : Int32
  priv mut last_change : String
  priv mut retarget_refusals : Int32
}

///|
pub fn SliceController::new(
  host : @runtime_abi.RuntimeHost,
  forms : TaskForms,
  feed : TaskListFeed,
) -> SliceController {
  {
    host,
    forms,
    feed,
    shell: ShellState::new(),
    list_h: 0,
    banner_h: 0,
    banner: "",
    title_h: 0,
    title: PANE_TITLE_NONE,
    stress: false,
    rows_owed: false,
    selected: "",
    link: "connecting",
    change_events: 0,
    last_change: "",
    retarget_refusals: 0,
  }
}

///|
pub fn SliceController::host(
  self : SliceController,
) -> @runtime_abi.RuntimeHost {
  self.host
}

///|
pub fn SliceController::forms(self : SliceController) -> TaskForms {
  self.forms
}

///|
pub fn SliceController::feed(self : SliceController) -> TaskListFeed {
  self.feed
}

///|
pub fn SliceController::list_handle(self : SliceController) -> Int32 {
  self.list_h
}

///|
pub fn SliceController::stress(self : SliceController) -> Bool {
  self.stress
}

///|
pub fn SliceController::selected(self : SliceController) -> String {
  self.selected
}

///|
pub fn SliceController::change_events(self : SliceController) -> Int32 {
  self.change_events
}

///|
pub fn SliceController::banner(self : SliceController) -> String {
  self.banner
}

///|
/// The one form script opened, `0` before mount.
pub fn SliceController::edit_form(self : SliceController) -> Int32 {
  self.operation_form(EDIT_OP)
}

///|
/// Finds the list the bundle mounted from `task_row` and the pane title,
/// creates the banner under the root node and asks for the first list. Run
/// once the host is mounted.
pub fn SliceController::on_mounted(self : SliceController) -> Unit {
  if self.list_h <= 0 &&
    self.host.vlist_handle_by_template(LIST_TEMPLATE) is Some(h) {
    self.list_h = h
    self.rows_owed = true
  }
  if self.title_h <= 0 &&
    self.host.text_handle_by_style(STYLE_PANE_TITLE) is Some(h) {
    self.title_h = h
    self.sync_pane_title() |> ignore
  }
  if self.banner_h <= 0 {
    self.banner = self.banner_text()
    self.banner_h = self.host.nb_rt_create_text(
      self.host.root_scope(),
      self.host.root_node(),
      BANNER_KEY_LO,
      BANNER_KEY_HI,
      self.banner,
      STYLE_BANNER,
    )
  }
  self.mount_shell()
  self.feed.request()
}

///|
fn SliceController::select_key(self : SliceController, key : String) -> Unit {
  self.selected = key
  if self.list_h > 0 {
    self.host.nb_rt_vlist_set_selected(self.list_h, key) |> ignore
  }
}

///|
/// Script picked a row. A task row retargets the edit form. In stress mode
/// every row is synthetic, and outside it a row the list no longer holds has
/// no task either: such a row clears the form, which then takes no edits and
/// saves nothing, and the pane title says so. The title is written here
/// only, from the task the form edits, so it can never name another one.
///
/// While a write is in flight or frozen the form cannot leave its task. In
/// stress mode a draft with edits, a secret or a conflict is kept rather than
/// cleared (script refuses alike, so the list highlight agrees). A refused
/// selection puts the list back on the last row accepted. Picking the task
/// already shown reloads it when the list holds a newer read and the draft is
/// untouched.
pub fn SliceController::on_selected(
  self : SliceController,
  key : String,
) -> Unit {
  let form = self.edit_form()
  let deletion = self.operation_form(DELETE_OP)
  guard deletion <= 0 || !self.forms.pinned(deletion) else { return }
  self.sync_orphan()
  if self.forms.slots.get(form) is Some({ orphaned: true, .. }) {
    self.select_key(self.forms.task_of(form))
    return
  }
  if !self.stress && form > 0 && self.forms.task_of(form) == key {
    self.select_key(key)
    self.show_create(false)
    self.refresh_form() |> ignore
    self.sync_pane_title() |> ignore
    return
  }
  let accepted = if form <= 0 {
    true
  } else if self.stress {
    self.forms.clear(form, keep_draft=true)
  } else {
    match self.feed.find(key) {
      Some(row) => self.forms.retarget(form, row)
      // Script took the row for a task, and picking another task discards
      // a draft.
      None => self.forms.clear(form, keep_draft=false)
    }
  }
  if accepted {
    self.select_key(key)
    if !self.stress && self.feed.find(key) is Some(row) {
      self.show_create(false)
      self.shell.record_interaction_notice(
        "Selected " +
        row.id +
        " (r" +
        row.revision.to_string() +
        ", by " +
        row.updated_by +
        ")",
      )
    }
  } else {
    self.retarget_refusals = self.retarget_refusals + 1
    if self.list_h > 0 {
      self.host.nb_rt_vlist_set_selected(self.list_h, self.selected) |> ignore
    }
  }
  self.sync_pane_title() |> ignore
}

///|
/// Brings the pane title in line with the form: the task it edits, else the
/// selected row with no task behind it. Returns `true` when it changed.
fn SliceController::sync_pane_title(self : SliceController) -> Bool {
  guard self.title_h > 0 else { return false }
  let form = self.edit_form()
  let task = if form > 0 { self.forms.task_of(form) } else { "" }
  let text = if task != "" {
    task
  } else if self.selected == "" {
    PANE_TITLE_NONE
  } else {
    self.selected + " · no task to edit"
  }
  guard text != self.title else { return false }
  guard self.host.nb_rt_set_text(self.title_h, text) == @runtime_abi.OK else {
    return false
  }
  self.title = text
  true
}

///|
/// Advances the bridge. A save that settles (committed, rejected, conflicted
/// or frozen) re-reads the list, so the next selection of the task is seeded
/// from what the server now holds, not from the read before the save.
pub fn SliceController::pump_forms(
  self : SliceController,
  transport : &@transport.HttpTransport,
) -> Unit {
  self.advance_forms(transport)
  self.settle_shell_forms()
}

///|
fn SliceController::advance_forms(
  self : SliceController,
  transport : &@transport.HttpTransport,
) -> Unit {
  let flying = []
  for form in self.write_forms() {
    if form > 0 && self.forms.in_flight(form) {
      flying.push(form)
      // A conflict read can be in flight after its write already settled.
      if self.forms.submit_result(form) is None {
        self.shell.pending.insert(form)
      }
    }
  }
  self.forms.pump(transport)
  for form in flying {
    if !self.forms.in_flight(form) {
      self.feed.request()
      break
    }
  }
}

///|
/// Reloads the edit form from the list when the list holds a newer read of
/// its task, the draft is untouched and settled, and no IME composition is
/// open (a reload would discard it). Returns `true` when it reloaded.
pub fn SliceController::refresh_form(self : SliceController) -> Bool {
  let form = self.edit_form()
  guard form > 0 else { return false }
  guard self.feed.find(self.forms.task_of(form)) is Some(row) else {
    return false
  }
  if self.host.composing_form() == Some(form) {
    return false
  }
  self.forms.refresh(form, row)
}

///|
/// Script switched the list between the live rows and 100,000 synthetic ones.
/// Script itself writes the synthetic count, so leaving stress mode owes the
/// live rows again.
pub fn SliceController::on_stress(self : SliceController, on : Bool) -> Unit {
  if self.stress != on {
    self.stress = on
    self.rows_owed = !on
  }
}

///|
/// A `changed` event of the server's `/events` stream.
pub fn SliceController::on_change_event(
  self : SliceController,
  id : String,
) -> Unit {
  self.change_events = self.change_events + 1
  self.last_change = id
  self.feed.request()
}

///|
/// The live link's state for the banner: `live`, `connecting`, `retrying`
/// or `revoked`. Reconnecting re-reads the list, which may have changed
/// while the stream was down.
pub fn SliceController::on_link(self : SliceController, state : String) -> Unit {
  if state == "live" && self.link != "live" {
    self.feed.request()
  }
  self.link = state
}

///|
fn SliceController::banner_text(self : SliceController) -> String {
  let count = self.feed.rows().length()
  let change = if self.last_change == "" {
    ""
  } else {
    " · change #" + self.last_change
  }
  "TaskDesk · " + count.to_string() + " tasks · SSE " + self.link + change
}

///|
/// Whether a tick still has network or scene work to do.
pub fn SliceController::active(self : SliceController) -> Bool {
  self.feed.active() || self.rows_owed
}

///|
/// Whether a tick at `now_ms` has work it can do right away: a list read
/// to start, or rows the list can take. Waiting on a reply or a retry delay
/// is not such work.
pub fn SliceController::needs_immediate_tick(
  self : SliceController,
  now_ms : UInt64,
) -> Bool {
  self.feed.ready_to_send(now_ms) || self.rows_ready()
}

///|
/// Milliseconds until a list read waiting out its retry delay may start, or
/// `-1` when none is waiting.
pub fn SliceController::next_retry_in_ms(
  self : SliceController,
  now_ms : UInt64,
) -> Int32 {
  match self.feed.next_retry_in_ms(now_ms) {
    Some(ms) => ms.to_int()
    None => -1
  }
}

///|
/// Whether the list is owed rows it can be given now.
fn SliceController::rows_ready(self : SliceController) -> Bool {
  self.rows_owed && !self.stress && self.list_h > 0 && self.feed.loads() > 0
}

///|
/// One host tick, outside any frame: advance the bridge, the list read, then
/// bring the list and banner up to date. Returns `true` when the scene may
/// have changed.
pub fn SliceController::tick(
  self : SliceController,
  bridge_transport : &@transport.HttpTransport,
  list_transport : &@transport.HttpTransport,
  now_ms : UInt64,
) -> Bool {
  guard self.host.state() is Mounted else { return false }
  // A write that settles (a conflict, a frozen intent, a reconciliation)
  // shows or hides the recovery buttons: that needs a frame too.
  let form = self.edit_form()
  let before = self.form_status(form)
  self.advance_forms(bridge_transport)
  match self.feed.pump(list_transport, now_ms) {
    Loaded => {
      self.rows_owed = true
      self.sync_orphan()
      self.shell.record_read_notice(
        "Synced " + self.feed.rows().length().to_string() + " tasks",
      )
    }
    Failed => self.shell.record_read_notice("Read tasks_list failed")
    AccessRevoked => self.shell.record_read_notice("Access revoked")
    Waiting => ()
  }
  // Publish writes last when both transports settle in this tick, so the
  // write receipt has a chance to be shown before a later list result.
  self.settle_shell_forms()
  // Every tick, not only when a read lands: a draft that was dirty or
  // composing then may since have settled.
  let reloaded = self.refresh_form()
  let shell_changed = self.shell_tick()
  let mut changed = reloaded ||
    self.form_status(form) != before ||
    shell_changed
  if self.rows_ready() {
    let rc = self.host.nb_rt_vlist_set_rows_json(
      self.list_h,
      rows_json(self.filtered_rows()),
    )
    if rc == @runtime_abi.OK {
      self.rows_owed = false
      changed = true
    }
  }
  let text = self.banner_text()
  if self.banner_h > 0 && text != self.banner {
    if self.host.nb_rt_set_text(self.banner_h, text) == @runtime_abi.OK {
      self.banner = text
      changed = true
    }
  }
  if self.sync_pane_title() {
    changed = true
  }
  // Bridge completions settle drafts and statuses outside any dispatch.
  self.host.sync_forms()
  self.sync_validation()
  changed
}

///|
fn SliceController::form_status(
  self : SliceController,
  form : Int32,
) -> @runtime_abi.FormStatus? {
  if form > 0 {
    Some(@runtime_abi.FormPort::status(self.forms, form))
  } else {
    None
  }
}

///|
/// A non-secret snapshot for acceptance harnesses: the list, the selection,
/// the live link and the edit form's public status.
pub fn SliceController::state_json(self : SliceController) -> String {
  let form = self.edit_form()
  let status : Json = if form > 0 {
    let st = @runtime_abi.FormPort::status(self.forms, form)
    {
      "dirty": Json::boolean(st.dirty),
      "in_flight": Json::boolean(st.in_flight),
      "has_conflict": Json::boolean(st.has_conflict),
      "has_frozen": Json::boolean(st.frozen_intent >= 0),
      "frozen_key": Json::string(st.frozen_key),
      "secret_has_value": Json::boolean(st.secret_has_value),
      "field_errors": Json::array(
        st.field_errors.map(e => Json::string(e.0 + " " + e.1)),
      ),
      "task": Json::string(self.forms.task_of(form)),
      "title": Json::string(
        @runtime_abi.FormPort::read_field(self.forms, form, "/title"),
      ),
      "base_revision": Json::string(
        @runtime_abi.FormPort::read_field(
          self.forms,
          form,
          "/expected_revision",
        ),
      ),
    }
  } else {
    Json::null()
  }
  Json::object({
    "list_h": Json::number(self.list_h.to_double()),
    "list_height": Json::number(self.shell.list_height.to_double()),
    "filter": Json::string(self.shell.filter),
    "search": Json::string(self.shell.query),
    "dark": Json::boolean(self.shell.dark),
    "creating": Json::boolean(self.shell.creating),
    "confirming_delete": Json::string(self.shell.confirming.unwrap_or("")),
    "status_line": Json::string(self.status_line()),
    "visible_rows": Json::array(
      self.filtered_rows().map(row => Json::string(row.id)),
    ),
    "stress": Json::boolean(self.stress),
    "rows": Json::array(
      self.feed
      .rows()
      .map(row => {
        Json::object({
          "id": Json::string(row.id),
          "title": Json::string(row.title),
          "status": Json::string(row.status),
          "revision": Json::number(row.revision.to_double()),
        })
      }),
    ),
    "loads": Json::number(self.feed.loads().to_double()),
    "selected": Json::string(self.selected),
    "link": Json::string(self.link),
    "change_events": Json::number(self.change_events.to_double()),
    "last_change": Json::string(self.last_change),
    "banner": Json::string(self.banner),
    "retarget_refusals": Json::number(self.retarget_refusals.to_double()),
    "form": status,
  }).stringify()
}
