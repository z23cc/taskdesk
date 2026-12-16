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
pub struct SliceController {
  priv host : @runtime_abi.RuntimeHost
  priv forms : TaskForms
  priv feed : TaskListFeed
  priv mut list_h : Int32
  priv mut banner_h : Int32
  priv mut banner : String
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
    list_h: 0,
    banner_h: 0,
    banner: "",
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
  match self.forms.open_slots(EDIT_OP) {
    [id, ..] => id
    [] => 0
  }
}

///|
/// The list the bundle mounted, when a platform can see `nb_rt_mount_vlist`
/// return (the Web host's own export).
pub fn SliceController::attach_list(
  self : SliceController,
  list_h : Int32,
) -> Unit {
  if list_h > 0 && self.list_h == 0 {
    self.list_h = list_h
    self.rows_owed = true
  }
}

///|
/// Finds the list the bundle mounted when no platform hook sees it (the
/// desktop's `QuickJsBundle` binds `nb_rt_*` straight to the host). Run right
/// after mount, while the list's selection is still the empty key: setting
/// it to `""` again is then a no-op on the list and `ERR_STALE_HANDLE` on any
/// other handle.
pub fn SliceController::locate_list(self : SliceController) -> Int32 {
  guard self.list_h == 0 else { return self.list_h }
  let limit = self.host.live_handles() + 64
  // Handles are `(generation << 20) | (slot + 1)`; a fresh host is on the
  // first generations.
  for gen in 1..<=4 {
    for slot in 0..<limit {
      let h = (gen << 20) | (slot + 1)
      if self.host.nb_rt_vlist_set_selected(h, "") == @runtime_abi.OK {
        self.attach_list(h)
        return h
      }
    }
  }
  0
}

///|
/// Creates the banner under the root node and asks for the first list.
pub fn SliceController::on_mounted(self : SliceController) -> Unit {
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
  self.feed.request()
}

///|
/// Script picked a row. A task row retargets the edit form; a synthetic
/// stress row (`syn-<n>`) has no task behind it. While the form's write is
/// in flight or frozen the form cannot leave its task, so the selection is
/// refused and the list is put back on that task (script refuses it too, for
/// the pane it renders). Picking the task already shown reloads it when the
/// list holds a newer read and the draft is untouched.
pub fn SliceController::on_selected(
  self : SliceController,
  key : String,
) -> Unit {
  let form = self.edit_form()
  if form > 0 && self.forms.task_of(form) == key {
    self.selected = key
    self.refresh_form() |> ignore
    return
  }
  let accepted = if form <= 0 {
    true
  } else {
    match self.feed.find(key) {
      Some(row) => self.forms.retarget(form, row)
      None => !self.forms.pinned(form)
    }
  }
  if accepted {
    self.selected = key
    return
  }
  self.retarget_refusals = self.retarget_refusals + 1
  self.selected = self.forms.task_of(form)
  if self.list_h > 0 {
    self.host.nb_rt_vlist_set_selected(self.list_h, self.selected) |> ignore
  }
}

///|
/// Advances the bridge. A save that settles (committed, rejected, conflicted
/// or frozen) re-reads the list, so the next selection of the task is seeded
/// from what the server now holds, not from the read before the save.
pub fn SliceController::pump_forms(
  self : SliceController,
  transport : &@transport.HttpTransport,
) -> Unit {
  let form = self.edit_form()
  let flying = form > 0 && self.forms.in_flight(form)
  self.forms.pump(transport)
  if flying && !self.forms.in_flight(form) {
    self.feed.request()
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
  if self.host.driver().ime_model() is Some({ marked_start, .. }) &&
    marked_start >= 0 {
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
    " · change #\{self.last_change}"
  }
  "TaskDesk · \{count} tasks · SSE \{self.link}\{change}"
}

///|
/// Whether a tick still has network or scene work to do.
pub fn SliceController::active(self : SliceController) -> Bool {
  self.feed.active() || self.rows_owed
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
  self.pump_forms(bridge_transport)
  if self.feed.pump(list_transport, now_ms) {
    self.rows_owed = true
  }
  // Every tick, not only when a read lands: a draft that was dirty or
  // composing then may since have settled.
  let mut changed = self.refresh_form()
  if self.rows_owed && !self.stress && self.list_h > 0 && self.feed.loads() > 0 {
    let rc = self.host.nb_rt_vlist_set_rows_json(
      self.list_h,
      rows_json(self.feed.rows()),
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
  // Bridge completions settle drafts and statuses outside any dispatch.
  self.host.sync_forms()
  changed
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
