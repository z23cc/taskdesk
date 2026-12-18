// `--verify-live`: the live acceptance run of the real binary.
//
// Everything a user would touch goes through `SignalMacHost::process` as the
// window would deliver it: pointer and wheel events, IME key interpretations,
// and assistive-technology actions (`SetValue`, `Press`). Only the window
// itself is a recorder, so the run needs no display. The run prints one
// `B3_*` marker line per milestone; `verify_b3_e2e.mjs` reacts to them (an
// external MCP write, a server restart) and checks the database.

///|
const FLAG_INVALID : UInt32 = 0x800

///|
/// The window side of a headless run: every frame is accepted, and what the
/// host hands the window is kept for the checks.
struct RecorderWindow {
  mut discards : Int32
  mut ax_bytes : FixedArray[Byte]?
  mut ax_packets : Int32
  mut ime_text : String
  mut ime_marked_len : Int32
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn submit(_, _) {
  Accepted
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn sync_ime_model(
  self,
  _active,
  _session,
  _seq,
  text,
  _sel_start,
  _sel_len,
  _marked_start,
  marked_len,
) {
  self.ime_text = text
  self.ime_marked_len = marked_len
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn sync_ime_geometry(
  _,
  _,
  _,
  _,
) {
  ()
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn discard_ime(self, _) {
  self.discards = self.discards + 1
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn write_clipboard(_, _) {
  ()
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn read_clipboard(_) {
  ""
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn ax_active(_) {
  true
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn ax_expire(_, _) {
  false
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn publish_ax(self, bytes, _) {
  self.ax_bytes = Some(bytes)
  self.ax_packets = self.ax_packets + 1
  true
}

///|
impl @mac.SignalWindowPort for RecorderWindow with fn now_ns(_) {
  @mac.host_now_ns()
}

///|
struct Rig {
  args : Args
  app : App
  mac : @mac.SignalMacHost
  win : RecorderWindow
  shaper : @engine.DeterministicMetricsShaper
  admin : @ob_macos.ClientPool
  mut admin_ticket : Int32
  nonce : String
}

///|
fn say(tag : String, body : Json) -> Unit {
  println("\{tag} \{body.stringify()}")
  @mac.host_flush_stdout()
}

///|
fn Rig::step(self : Rig) -> Unit {
  self.turn() |> ignore
}

///|
fn Rig::turn(self : Rig) -> Int32 {
  self.app.turn(() => self.mac.step(self.shaper) |> ignore, () => {
    self.mac.needs_frame()
  })
}

///|
fn Rig::wait_recovery_turn(
  self : Rig,
  label : String,
  timeout_ms : UInt64,
  ready : () -> Bool,
  buttons : Array[String],
) -> Unit raise {
  guard !ready() else {
    fail("\{label} was already set before observing its turn")
  }
  guard self.find_text("Save Task") is Some(save) else {
    fail("Save Task is missing before the \{label} check")
  }
  self.click(save)
  let deadline = now_ms() + timeout_ms
  let mut steps = 0
  while !ready() {
    if now_ms() >= deadline {
      fail("timed out waiting for \{label}: \{self.app.ctl.state_json()}")
    }
    steps = self.turn()
  }
  guard steps == 2 &&
    buttons
    .iter()
    .all(button => {
      self.find_text(button) is Some(node) && node.presented_rect.h > 0.0
    }) else {
    fail(
      "\{label} took \{steps} steps or did not present its recovery buttons in that turn",
    )
  }
  say("B3_C0_RECOVERY", { "status": label, "steps": steps.to_double() })
}

///|
/// Steps until `ready` holds, or fails after `timeout_ms`.
fn Rig::wait(
  self : Rig,
  label : String,
  timeout_ms : UInt64,
  ready : () -> Bool raise,
) -> Unit raise {
  let deadline = now_ms() + timeout_ms
  while !ready() {
    if now_ms() > deadline {
      fail("timed out waiting for \{label}: \{self.app.ctl.state_json()}")
    }
    self.step()
  }
}

///|
fn Rig::send(self : Rig, events : Array[@engine.HostEvent]) -> Unit {
  self.mac.process({ items: [Events(1U, events)], max_barrier_serial: 0UL, })
  |> ignore
}

///|
fn Rig::ax(self : Rig, action : @host.AxAction) -> Unit {
  self.mac.process({ items: [AxAction(1U, action)], max_barrier_serial: 0UL, })
  |> ignore
}

///|
fn Rig::nodes(self : Rig) -> Array[@engine.AxSceneNode] {
  self.app.host.driver().scene().collect_ax_scene_nodes()
}

///|
fn Rig::find_text(self : Rig, text : String) -> @engine.AxSceneNode? {
  self.nodes().iter().find_first(n => n.kind is Text && n.text == text)
}

///|
fn Rig::list_node(self : Rig) -> @engine.AxSceneNode raise {
  match
    self
    .nodes()
    .iter()
    .find_first(n => (n.control_flags & @engine.ctrl_virtual_list) != 0U) {
    Some(n) => n
    None => fail("no virtual list in the scene")
  }
}

///|
/// The first input after the label `label` in tree order: the managed widget
/// `TaskDeskSlice.tsx` puts right after it.
fn Rig::field_after(self : Rig, label : String) -> @engine.AxSceneNode raise {
  let nodes = self.nodes()
  let mut seen = false
  for n in nodes {
    if seen &&
      (n.control_flags & (@engine.ctrl_text_input | @engine.ctrl_focusable)) !=
      0U {
      return n
    }
    if n.kind is Text && n.text == label {
      seen = true
    }
  }
  fail("no field after the label \{label}")
}

///|
fn packed(n : @engine.AxSceneNode) -> UInt64 {
  (n.id.gen.to_uint64() << 32) | n.id.idx.reinterpret_as_uint().to_uint64()
}

///|
fn Rig::click_at(self : Rig, x : Float, y : Float) -> Unit {
  let ts = @mac.host_now_ns()
  self.send([
    Pointer(1U, ts, 0U, Down, Primary, 0U, x, y),
    Pointer(1U, ts, 0U, Up, Primary, 0U, x, y),
  ])
}

///|
fn Rig::click(self : Rig, n : @engine.AxSceneNode) -> Unit {
  let r = n.presented_rect
  self.click_at(r.x + r.w / 2.0, r.y + r.h / 2.0)
}

///|
/// Clicks the visible button labelled `label`, waiting for it to show.
fn Rig::press(self : Rig, label : String) -> Unit raise {
  self.wait("the \{label} button", 10_000UL, () => {
    self.find_text(label) is Some(n) && n.presented_rect.h > 0.0
  })
  self.click(self.find_text(label).unwrap())
  self.step()
}

///|
fn Rig::scroll(self : Rig, list : @engine.AxSceneNode, dy : Float) -> Unit {
  let r = list.presented_rect
  self.send([
    Scroll(
      1U,
      @mac.host_now_ns(),
      None,
      None,
      false,
      0U,
      r.x + r.w / 2.0,
      r.y + r.h / 2.0,
      0.0,
      dy,
    ),
  ])
}

///|
fn Rig::scroll_y(self : Rig, list : @engine.AxSceneNode) -> Double {
  match self.app.host.driver().scene().scroll_offset_d(list.id) {
    Some((_, y)) => y
    None => 0.0
  }
}

///|
fn Rig::edit_form(self : Rig) -> Int32 {
  self.app.ctl.edit_form()
}

///|
fn Rig::status(self : Rig) -> @runtime_abi.FormStatus {
  @runtime_abi.FormPort::status(self.app.ctl.forms(), self.edit_form())
}

///|
fn Rig::field(self : Rig, pointer : String) -> String {
  @runtime_abi.FormPort::read_field(
    self.app.ctl.forms(),
    self.edit_form(),
    pointer,
  )
}

///|
fn Rig::row(self : Rig, title_prefix : String) -> @shared.TaskRow raise {
  for row in self.app.ctl.feed().rows() {
    if row.title.has_prefix(title_prefix) {
      return row
    }
  }
  fail("no task titled \{title_prefix}*")
}

///|
fn Rig::row_by_id(self : Rig, id : String) -> @shared.TaskRow? {
  self.app.ctl.feed().find(id)
}

///|
/// Clicks the list row of `id` the way a user would, then waits for the edit
/// form to be retargeted to it.
fn Rig::select(self : Rig, id : String) -> Unit raise {
  self.click_row(id)
  self.wait("the form to edit \{id}", 10_000UL, () => {
    self.app.ctl.forms().task_of(self.edit_form()) == id
  })
}

///|
/// Clicks the list row of `id` the way a user would.
fn Rig::click_row(self : Rig, id : String) -> Unit raise {
  let list = self.list_node()
  // Back to the top first: the list may still sit where stress mode left it.
  for _ in 0..<8 {
    self.scroll(list, -100000.0)
    self.step()
  }
  let rows = self.app.ctl.feed().rows()
  guard rows.search_by(r => r.id == id) is Some(index) else {
    fail("task \{id} is not in the list")
  }
  let list = self.list_node()
  let y = list.presented_rect.y +
    Float::from_double(index.to_double() * 44.0 + 22.0 - self.scroll_y(list))
  self.click_at(list.presented_rect.x + 40.0, y)
}

///|
fn Rig::set_value(
  self : Rig,
  field : @engine.AxSceneNode,
  value : String,
) -> Unit {
  self.ax(SetValue(packed(field), value))
  self.step()
}

///|
fn Rig::admin_call(
  self : Rig,
  verb : @spec.HttpMethod,
  path : String,
) -> Int32 raise {
  self.admin_ticket += 1
  let job = (self.admin_ticket, @transport.OpHttpRequest::new(verb~, path~))
  let deadline = now_ms() + 15_000UL
  while now_ms() < deadline {
    self.step()
    match @transport.HttpTransport::poll(self.admin, [job]) {
      Some((_, Ok(reply))) => return reply.status
      Some((_, Err(_))) => return 0
      None => ()
    }
  }
  fail("admin call \{path} did not complete")
}

///|
/// What script, the AX tree and the scene can see of `secret`: nothing.
fn Rig::assert_secret_hidden(
  self : Rig,
  secret : String,
  form? : Int32,
) -> Json raise {
  let form = form.unwrap_or_else(() => self.edit_form())
  let state = self.app.ctl.state_json()
  let snapshot = match self.app.ctl.forms().persistable_snapshot(form) {
    Some(json) => json.stringify()
    None => ""
  }
  let ax = match self.win.ax_bytes {
    Some(bytes) => {
      let sb = StringBuilder()
      let mut i = 32
      while i + 1 < bytes.length() {
        sb.write_char(
          Int32::unsafe_to_char(
            bytes[i].to_int() | (bytes[i + 1].to_int() << 8),
          ),
        )
        i += 2
      }
      sb.to_string()
    }
    None => ""
  }
  let scene = self.nodes().map(n => n.text).join("\n")
  for
    entry in [
      ("state", state),
      ("snapshot", snapshot),
      ("ax", ax),
      ("scene", scene),
    ] {
    if entry.1.contains(secret) {
      fail("the audit note leaked into the \{entry.0}")
    }
  }
  if !@runtime_abi.FormPort::status(self.app.ctl.forms(), form).secret_has_value {
    fail("the audit note never reached the bridge")
  }
  {
    "state": Json::boolean(false),
    "snapshot": Json::boolean(false),
    "ax": Json::boolean(false),
    "scene": Json::boolean(false),
    "secret_has_value": Json::boolean(true),
  }
}

///|
/// Asks the harness for an external MCP write and waits for the change
/// stream to carry it into the list. Returns the milliseconds that took.
fn Rig::external_write(self : Rig, id : String, title : String) -> UInt64 raise {
  say("B3_MCP", { "task": Json::string(id), "title": Json::string(title) })
  let started = now_ms()
  let events = self.app.ctl.change_events()
  self.wait("the MCP write to reach the list", 15_000UL, () => {
    self.row_by_id(id) is Some(row) && row.title == title
  })
  let elapsed = now_ms() - started
  say("B3_MCP_SEEN", {
    "task": Json::string(id),
    "change_events": Json::number(
      (self.app.ctl.change_events() - events).to_double(),
    ),
  })
  elapsed
}

// -- scenarios ----------------------------------------------------------------

///|
fn Rig::scenario_rows(self : Rig) -> Unit raise {
  self.press("100k stress")
  self.wait("100,000 synthetic rows", 10_000UL, () => {
    self.list_node().vl_total_rows == 100_000
  })
  for _ in 0..<4 {
    self.mac.step(self.shaper) |> ignore
  }
  let list = self.list_node()
  let entries = self.app.qjs.js_entries()
  let host_calls = self.app.qjs.host_calls()
  let accepted = self.mac.stat(0)
  // The network is left alone for the measurement: only wheel input and
  // frames run.
  for _ in 0..<240 {
    self.scroll(list, 120.0)
    self.mac.step(self.shaper) |> ignore
  }
  let scroll_entries = self.app.qjs.js_entries() - entries
  let scroll_host_calls = self.app.qjs.host_calls() - host_calls
  let frames = self.mac.stat(0) - accepted
  let sy = self.scroll_y(list)
  if scroll_entries != 0L ||
    scroll_host_calls != 0L ||
    frames != 240 ||
    sy < 20_000.0 {
    fail(
      "scroll: entries=\{scroll_entries} host_calls=\{scroll_host_calls} frames=\{frames} y=\{sy}",
    )
  }
  let lr = list.presented_rect
  let click_y = lr.y + 100.0
  let expected = "syn-\{((100.0 + sy) / 44.0).floor().to_int()}"
  let logged = self.app.bundle.log.length()
  self.click_at(lr.x + 40.0, click_y)
  self.mac.step(self.shaper) |> ignore
  let log = self.app.bundle.log
  if log.length() != logged + 1 {
    fail("the row click dispatched \{log.length() - logged} times")
  }
  let d = log[logged]
  if d.rc != 0 ||
    d.action != "select_task" ||
    d.payload != expected ||
    d.entries != 1L {
    fail(
      "row click: \{d.action} \{d.payload} entries=\{d.entries}, expected \{expected}",
    )
  }
  say("B3_S1", {
    "frames": Json::number(frames.to_double()),
    "scroll_js_entries": Json::number(scroll_entries.to_double()),
    "scroll_host_calls": Json::number(scroll_host_calls.to_double()),
    "scroll_y": Json::number(sy),
    "click_action": Json::string(d.action),
    "click_key": Json::string(d.payload),
    "expected_key": Json::string(expected),
    "click_js_entries": Json::number(d.entries.to_double()),
  })
  self.press("Live tasks")
  self.wait("the live rows to come back", 10_000UL, () => {
    let n = self.app.ctl.feed().rows().length()
    n > 0 && self.list_node().vl_total_rows == n
  })
}

///|
fn Rig::click_stress_row(self : Rig) -> String raise {
  let list = self.list_node()
  let offset : Float = 100.0
  let index = ((offset.to_double() + self.scroll_y(list)) / 44.0)
    .floor()
    .to_int()
  self.click_at(list.presented_rect.x + 40.0, list.presented_rect.y + offset)
  self.step()
  "syn-\{index}"
}

///|
fn Rig::scenario_idle_and_stress(self : Rig) -> Unit raise {
  self.wait("the idle host", 10_000UL, () => {
    // The SSE stream keeps polling while live, even with no work to present.
    !self.app.ctl.active() &&
    !self.app.list_pool.active() &&
    !self.app.bridge_pool.active() &&
    !self.mac.needs_frame()
  })
  let calls = Ref(0)
  let steps = self.app.turn(
    () => {
      calls.val += 1
      self.mac.step(self.shaper) |> ignore
    },
    () => self.mac.needs_frame(),
  )
  guard steps == 1 && calls.val == 1 else {
    fail("idle turn reported \{steps} steps and ran \{calls.val}")
  }
  say("B3_C0_IDLE", { "steps": Json::number(steps.to_double()) })

  let clean = self.row("B3 IME target")
  self.select(clean.id)
  // The click referred to a row from an earlier list snapshot.
  let vanished = "tsk_vanished"
  self.app.ctl.on_selected(vanished)
  self.wait("the pane for a vanished row", 5_000UL, () => {
    self.app.ctl.forms().task_of(self.edit_form()) == "" &&
    self.find_text("\{vanished} · no task to edit") is Some(_)
  })
  let errors = self.app.host.bundle_errors()
  let logged_save = self.app.bundle.log.length()
  self.press("Save Task")
  guard self.app.bundle.log.get(logged_save) is Some(saved) &&
    saved.action == "submit_edit" &&
    saved.rc == 0 &&
    self.app.host.bundle_errors() == errors &&
    !self.app.bridge_pool.active() &&
    !self.status().in_flight else {
    fail(
      "Save Task on a vanished row must succeed without a write or dispatch error",
    )
  }
  say("B3_C0_VANISHED", {
    "key": vanished,
    "save_rc": 0.0,
    "bundle_errors": errors.0.to_double(),
  })

  // Move to a different script selection before selecting the clean task again.
  self.select(self.row("B3 Review target").id)
  self.select(clean.id)
  guard !self.status().dirty else { fail("expected a clean draft") }
  self.press("100k stress")
  self.wait("synthetic rows for a clean form", 10_000UL, () => {
    self.list_node().vl_total_rows == 100_000
  })
  let key = self.click_stress_row()
  let pane = "\{key} · no task to edit"
  self.wait("the empty form on the synthetic row", 10_000UL, () => {
    self.app.ctl.selected() == key &&
    self.app.ctl.forms().task_of(self.edit_form()) == "" &&
    self.find_text(pane) is Some(_)
  })
  self.press("Save Task")
  guard self.app.ctl.forms().task_of(self.edit_form()) == "" &&
    !self.status().in_flight &&
    !self.app.bridge_pool.active() else {
    fail("Save Task on \{key} started a write or retargeted the form")
  }
  self.press("Live tasks")
  self.wait("live rows for the dirty-draft check", 10_000UL, () => {
    self.list_node().vl_total_rows == self.app.ctl.feed().rows().length()
  })

  let dirty = self.row("B3 Review target")
  self.select(dirty.id)
  let draft = "C0 unsaved title"
  self.set_value(self.field_after("Title"), draft)
  guard self.status().dirty && self.field("/title") == draft else {
    fail("expected the title edit to dirty the draft")
  }
  let toggle = self.find_text("100k stress").unwrap().presented_rect
  let list = self.list_node()
  guard self.app.ctl.feed().rows().search_by(r => r.id == clean.id)
    is Some(index) else {
    fail("the second real task is missing from the live rows")
  }
  let tx = toggle.x + toggle.w / 2.0
  let ty = toggle.y + toggle.h / 2.0
  let rx = list.presented_rect.x + 40.0
  let ry = list.presented_rect.y +
    Float::from_double(index.to_double() * 44.0 + 22.0 - self.scroll_y(list))
  let ts = @mac.host_now_ns()
  let batch_start = self.app.bundle.log.length()
  self.send([
    Pointer(1U, ts, 0U, Down, Primary, 0U, tx, ty),
    Pointer(1U, ts, 0U, Up, Primary, 0U, tx, ty),
    Pointer(1U, ts, 0U, Down, Primary, 0U, rx, ry),
    Pointer(1U, ts, 0U, Up, Primary, 0U, rx, ry),
  ])
  self.step()
  guard self.app.bundle.log.get(batch_start) is Some(toggle) &&
    self.app.bundle.log.get(batch_start + 1) is Some(click) &&
    toggle.action == "toggle_stress" &&
    click.action == "select_task" &&
    click.payload == clean.id &&
    self.app.ctl.selected() == dirty.id &&
    self.app.ctl.forms().task_of(self.edit_form()) == dirty.id &&
    self.field("/title") == draft else {
    fail(
      "a real row click in the stress toggle batch did not keep the dirty draft",
    )
  }
  say("B3_C0_BATCH", { "clicked": clean.id, "kept": dirty.id })
  self.wait("synthetic rows for a dirty form", 10_000UL, () => {
    self.list_node().vl_total_rows == 100_000
  })
  let logged = self.app.bundle.log.length()
  let refused = self.click_stress_row()
  guard self.app.bundle.log.last() is Some(event) &&
    self.app.bundle.log.length() > logged &&
    event.action == "select_task" &&
    event.payload == refused &&
    self.app.ctl.selected() == dirty.id &&
    self.app.ctl.forms().task_of(self.edit_form()) == dirty.id &&
    self.find_text(dirty.id) is Some(_) &&
    self.status().dirty &&
    self.field("/title") == draft else {
    fail(
      "dirty stress click \{refused} did not keep the selected task and draft",
    )
  }
  say("B3_C0_STRESS", {
    "clean_key": Json::string(key),
    "pane": Json::string(pane),
    "task": Json::string(clean.id),
    "revision": Json::number(clean.revision.to_double()),
    "refused_key": Json::string(refused),
    "draft_kept": Json::boolean(true),
  })
  self.press("Live tasks")
  self.wait("the live rows to come back", 10_000UL, () => {
    self.list_node().vl_total_rows == self.app.ctl.feed().rows().length()
  })
}

///|
fn Rig::scenario_ime(self : Rig) -> String raise {
  let target = self.row("B3 IME target")
  self.select(target.id)
  self.wait("the title field to show the task", 10_000UL, () => {
    self.field("/title") == target.title
  })
  // A committed edit first, so the draft the remote write meets is dirty.
  self.set_value(self.field_after("Priority"), "4")
  self.wait("the priority edit", 5_000UL, () => {
    self.status().dirty && self.field("/priority") == "4"
  })
  let title = self.field_after("Title")
  self.click(title)
  self.wait("the title field to take focus", 10_000UL, () => {
    self.app.host.driver().ime_model() is Some(m) && m.active
  })
  let session = self.app.host.driver().ime_model().unwrap().session
  let marked = "ren wu"
  let ts = @mac.host_now_ns()
  self.send([
    Key(1U, ts, 0U, 0U, Down, true, false, session, 0UL, "", [
      SetMarkedText(-1, 0, marked.length(), 0, marked, []),
    ]),
  ])
  self.step()
  self.wait("the composition to show", 5_000UL, () => {
    self.win.ime_marked_len == marked.length() &&
    self.win.ime_text.contains(marked)
  })
  let before_dirty = self.status().dirty
  let remote = "MCP 远程改名 \{self.nonce}"
  let latency = self.external_write(target.id, remote)
  // The change reached the list; the composing field and its draft did not
  // move.
  let model = self.app.host.driver().ime_model().unwrap()
  let kept = model.marked_len == marked.length() &&
    model.text.contains(marked) &&
    self.win.ime_text.contains(marked)
  let discards = self.mac.stat(1) + self.win.discards
  let draft_title = self.field("/title")
  let draft_priority = self.field("/priority")
  if !kept ||
    discards != 0 ||
    draft_title != target.title ||
    draft_priority != "4" ||
    !before_dirty ||
    !self.status().dirty {
    fail(
      "IME under a remote write: kept=\{kept} discards=\{discards} title=\{draft_title} priority=\{draft_priority} dirty_before=\{before_dirty}",
    )
  }
  let committed = "任务"
  self.send([
    Key(1U, @mac.host_now_ns(), 0U, 0U, Down, true, false, session, 0UL, "", [
      InsertText(-1, 0, committed),
    ]),
  ])
  self.step()
  self.wait("the committed text to reach the draft", 5_000UL, () => {
    self.status().dirty && self.field("/title").contains(committed)
  })
  say("B3_S2", {
    "task": Json::string(target.id),
    "sync_ms": Json::number(latency.to_double()),
    "discard_ime": Json::number(discards.to_double()),
    "marked_kept": Json::boolean(kept),
    "marked_text": Json::string(model.text),
    "draft_title_during_sync": Json::string(draft_title),
    "dirty_before_sync": Json::boolean(before_dirty),
    "draft_priority_after_sync": Json::string(draft_priority),
    "committed_title": Json::string(self.field("/title")),
    "remote_title": Json::string(remote),
  })
  target.id
}

///|
fn Rig::focus_packet(self : Rig) -> @host.DecodedNbax raise {
  guard self.win.ax_bytes is Some(bytes) &&
    @host.decode_nbax_v5(bytes) is Ok(packet) else {
    fail("missing NBAX v5 packet")
  }
  packet
}

///|
fn focus_id(packet : @host.DecodedNbax) -> UInt64 {
  if packet.focused_idx < 0 {
    0UL
  } else {
    packet.nodes[packet.focused_idx].packed_id
  }
}

///|
fn Rig::focus_key(
  self : Rig,
  vk : UInt32,
  mods~ : UInt32 = 0U,
  chars~ : String = "",
) -> Unit {
  let selector = match vk {
    n if n == @engine.vk_return => @engine.sel_insert_newline
    n if n == @engine.vk_escape => @engine.sel_cancel_operation
    n if n == @engine.vk_tab && mods == @engine.mod_shift =>
      @engine.sel_insert_backtab
    n if n == @engine.vk_tab => @engine.sel_insert_tab
    _ => 0U
  }
  let interps : Array[@engine.KeyInterp] = if selector != 0U {
    [Selector(selector)]
  } else {
    []
  }
  self.send([
    Key(
      1U,
      @mac.host_now_ns(),
      vk,
      mods,
      Down,
      false,
      false,
      0U,
      0UL,
      chars,
      interps,
    ),
  ])
  self.step()
}

///|
fn Rig::keymap_hit(
  self : Rig,
  action : String,
  vk : UInt32,
  mods~ : UInt32 = 0U,
  chars~ : String = "",
) -> Unit raise {
  let log = self.app.bundle.log
  let before = log.length()
  self.focus_key(vk, mods~, chars~)
  if log.length() != before + 1 {
    fail(
      "keymap \{action}: expected one dispatch, got \{log.length() - before}",
    )
  }
  let actual = log[before]
  if actual.action != action || actual.entries != 1L || actual.rc != 0 {
    fail(
      "keymap \{action}: \{actual.action} entries=\{actual.entries} rc=\{actual.rc}",
    )
  }
}

///|
fn Rig::scenario_focus_keymap(self : Rig) -> Unit raise {
  let target = self.row("MCP reload source")
  self.select(target.id)
  let title = self.field_after("Title")
  self.click(title)
  self.step()
  let detail = packed(title)
  let before = self.focus_packet()
  guard focus_id(before) == detail else { fail("detail field was not focused") }
  self.keymap_hit("focus_list", @engine.vk_f6)
  let list = self.focus_packet()
  guard list.focused_idx >= 0 &&
    list.nodes[list.focused_idx].label == "100k stress" else {
    fail("F6 did not focus the task list")
  }
  self.keymap_hit("focus_detail", @engine.vk_f6)
  guard focus_id(self.focus_packet()) == detail else {
    fail("F6 did not return to task details")
  }
  let miss_before = self.app.qjs.js_entries()
  self.focus_key(@engine.vk_f7)
  let miss = self.app.qjs.js_entries() - miss_before
  guard miss == 0L else { fail("unmatched F7 entered JS \{miss} times") }

  let keyboard_title = "B3 shortcut \{self.nonce}"
  self.set_value(title, keyboard_title)
  self.keymap_hit("submit_edit", 0U, mods=@engine.mod_meta, chars="s")
  self.wait("the keyboard save", 10_000UL, () => {
    self.row_by_id(target.id) is Some(row) &&
    row.title == keyboard_title &&
    !self.status().dirty
  })
  let palette_title = "B3 palette \{self.nonce}"
  self.set_value(title, palette_title)
  self.keymap_hit("open_palette", 0U, mods=@engine.mod_meta, chars="k")
  let open = self.focus_packet()
  let query = packed(self.field_after("Command input"))
  guard open.nodes.iter().any(n => n.label == "Command palette") &&
    focus_id(open) == query else {
    fail("opening the command palette did not publish and focus its input")
  }
  let trap_before = self.app.qjs.js_entries()
  self.focus_key(@engine.vk_tab, mods=@engine.mod_shift)
  let wrap = self.focus_packet()
  guard wrap.focused_idx >= 0 && wrap.nodes[wrap.focused_idx].label == "Close" else {
    fail("Shift+Tab from the command input did not wrap to Close")
  }
  self.focus_key(@engine.vk_tab)
  self.focus_key(0U, mods=@engine.mod_meta, chars="s")
  guard focus_id(self.focus_packet()) == query &&
    self.app.qjs.js_entries() == trap_before &&
    self.status().dirty else {
    fail("Tab escaped the palette or the outer Save shortcut fired")
  }
  self.focus_key(@engine.vk_tab)
  self.keymap_hit("next_command", @engine.vk_down)
  guard self.find_text("Run Focus task list") is Some(_) else {
    fail("Down did not select the next command")
  }
  self.keymap_hit("previous_command", @engine.vk_up)
  self.focus_key(@engine.vk_tab, mods=@engine.mod_shift)
  guard focus_id(self.focus_packet()) == query else {
    fail("Shift+Tab from the selected command did not return to the input")
  }

  let ime_before = self.app.qjs.js_entries()
  let discard_before = self.mac.stat(1) + self.win.discards
  let session = self.app.host.driver().ime_model().unwrap().session
  self.send([
    Key(1U, @mac.host_now_ns(), 0U, 0U, Down, true, false, session, 0UL, "", [
      SetMarkedText(-1, 0, 6, 0, "ren wu", []),
    ]),
  ])
  self.step()
  self.focus_key(@engine.vk_return)
  guard self.win.ime_marked_len == 6 &&
    self.win.ime_text == "ren wu" &&
    focus_id(self.focus_packet()) == query else {
    fail("Enter interrupted the marked palette text")
  }
  self.send([
    Key(1U, @mac.host_now_ns(), 0U, 0U, Down, true, false, session, 0UL, "", [
      InsertText(-1, 0, "任务"),
    ]),
  ])
  self.step()
  let composed = self.focus_packet()
  let ime = self.app.qjs.js_entries() - ime_before
  let discards = self.mac.stat(1) + self.win.discards - discard_before
  guard ime == 0L &&
    discards == 0 &&
    focus_id(composed) == query &&
    self.win.ime_marked_len == 0 &&
    self.win.ime_text == "任务" else {
    fail(
      "palette composition: JS entries=\{ime}, discard_ime=\{discards}, text=\{self.win.ime_text}",
    )
  }

  self.focus_key(@engine.vk_tab, mods=@engine.mod_shift)
  let close = self.focus_packet()
  guard close.focused_idx >= 0 &&
    close.nodes[close.focused_idx].label == "Close" else {
    fail("expected Close to have focus before pressing Enter")
  }
  self.keymap_hit("close_palette", @engine.vk_return)
  let closed = self.focus_packet()
  guard !closed.nodes.iter().any(n => n.label == "Command palette") &&
    focus_id(closed) == detail &&
    self.status().dirty else {
    fail("Enter on Close did not restore focus and keep the draft dirty")
  }
  self.keymap_hit("open_palette", 0U, mods=@engine.mod_meta, chars="k")
  guard focus_id(self.focus_packet()) == query && self.win.ime_text == "" else {
    fail("opening did not clear the command input")
  }
  self.keymap_hit("close_palette", @engine.vk_escape)
  let escaped = self.focus_packet()
  guard !escaped.nodes.iter().any(n => n.label == "Command palette") &&
    focus_id(escaped) == detail else {
    fail("Escape did not hide the palette and return focus to the detail field")
  }
  self.keymap_hit("open_palette", 0U, mods=@engine.mod_meta, chars="k")
  self.keymap_hit("run_palette", @engine.vk_return)
  self.wait("the palette Save Task command", 10_000UL, () => {
    self.row_by_id(target.id) is Some(row) &&
    row.title == palette_title &&
    !self.status().dirty
  })
  guard focus_id(self.focus_packet()) == detail else {
    fail("running Save Task did not restore focus")
  }
  self.keymap_hit("open_palette", 0U, mods=@engine.mod_meta, chars="k")
  self.focus_key(@engine.vk_tab)
  self.keymap_hit("next_command", @engine.vk_down)
  self.keymap_hit("run_palette", @engine.vk_return)
  guard focus_id(self.focus_packet()) == focus_id(list) else {
    fail("command did not focus the task list")
  }
  self.keymap_hit("open_palette", 0U, mods=@engine.mod_meta, chars="k")
  self.focus_key(@engine.vk_tab)
  self.keymap_hit("previous_command", @engine.vk_up)
  self.keymap_hit("run_palette", @engine.vk_return)
  guard focus_id(self.focus_packet()) == detail else {
    fail("command did not focus task details")
  }
  say("B3_S6", {
    "hit_js_entries": Json::number(1),
    "miss_js_entries": Json::number(miss.to_double()),
    "ime_js_entries": Json::number(ime.to_double()),
    "discard_ime": Json::number(discards.to_double()),
    "marked_kept": Json::boolean(true),
    "committed_text": Json::string("任务"),
    "trap": Json::boolean(true),
    "restored": Json::boolean(true),
    "nbax_version": Json::number(5),
    "keyboard_save": Json::boolean(true),
    "palette_save": Json::boolean(true),
    "close_enter_kept_draft": Json::boolean(true),
    "palette_input_reset": Json::boolean(true),
    "palette_focus_commands": Json::boolean(true),
  })
}

///|
fn Rig::scenario_conflict(self : Rig, id : String) -> Unit raise {
  // The draft is dirty and based on the revision before the MCP write.
  let secret = "audit-conflict-\{self.nonce}"
  self.set_value(self.field_after("Audit note"), secret)
  self.wait("the audit note to reach the bridge", 5_000UL, () => {
    self.status().secret_has_value
  })
  let hidden = self.assert_secret_hidden(secret)
  let mine = self.field("/title")
  self.wait_recovery_turn("409", 15_000UL, () => self.status().has_conflict, [
    "Rebase & Keep Mine", "Reload Server",
  ])
  if !self.status().secret_has_value {
    fail("the conflict dropped the audit note")
  }
  self.press("Rebase & Keep Mine")
  self.wait("the rebase", 15_000UL, () => {
    !self.status().has_conflict && !self.status().in_flight
  })
  let kept_secret = self.status().secret_has_value
  if !kept_secret {
    fail("KeepLocalDraft dropped the audit note")
  }
  self.press("Save Task")
  self.wait("the rebased save", 15_000UL, () => {
    self.row_by_id(id) is Some(row) &&
    row.title == mine &&
    !self.status().dirty &&
    !self.status().in_flight
  })
  let saved = self.row_by_id(id).unwrap()
  say("B3_409_KEEP", {
    "task": Json::string(id),
    "title": Json::string(saved.title),
    "revision": Json::number(saved.revision.to_double()),
    "secret_kept_through_conflict": Json::boolean(kept_secret),
    "secret_hidden": hidden,
  })
  // A second conflict, resolved by reloading the server's task. The local
  // edit comes first: an untouched form follows the MCP write instead.
  let remote = "MCP reload source \{self.nonce}"
  self.set_value(self.field_after("Title"), "本地修改 local edit")
  self.wait("the local edit", 5_000UL, () => self.status().dirty)
  self.external_write(id, remote) |> ignore
  if self.field("/title") != "本地修改 local edit" {
    fail("the MCP write overwrote the dirty draft")
  }
  self.press("Save Task")
  self.wait("the second 409", 15_000UL, () => self.status().has_conflict)
  assert_eq(self.admin_call(Post, "/__fail_task"), 200)
  self.press("Reload Server")
  self.press("Retry Refresh")
  self.wait("the retry snapshot", 15_000UL, () => {
    self.status().has_conflict &&
    !self.status().in_flight &&
    self.find_text("Reload Server") is Some(node) &&
    node.presented_rect.h > 0.0
  })
  assert_eq(self.field("/title"), "本地修改 local edit")
  self.press("Reload Server")
  self.wait("the reload", 15_000UL, () => {
    !self.status().has_conflict &&
    !self.status().dirty &&
    self.field("/title") == remote
  })
  self.wait("the title widget to show the server title", 5_000UL, () => {
    self.field_after("Title").text == remote
  })
  say("B3_409_RELOAD", {
    "task": Json::string(id),
    "title": Json::string(self.field("/title")),
    "base_revision": Json::string(self.field("/expected_revision")),
  })
}

///|
fn Rig::assert_inline_error(
  self : Rig,
  message : String,
  field : String,
) -> Unit raise {
  let owner = self.field_after(field)
  let mut presented = None
  self.wait("the visible error and its NBAX owner: " + message, 5_000UL, () => {
    guard self.win.ax_bytes is Some(bytes) &&
      @host.decode_nbax_v5(bytes) is Ok(packet) else {
      return false
    }
    presented = packet.nodes
      .iter()
      .find_first(error => {
        error.role is ErrorMessage &&
        error.label == message &&
        error.rect.h > 0.0 &&
        error.row_index >= 0 &&
        packet.nodes[error.row_index].packed_id == packed(owner) &&
        (packet.nodes[error.row_index].flags & FLAG_INVALID) != 0U
      })
    presented is Some(_)
  })
  let rect = presented.unwrap().rect
  let (width, height) = self.app.host.driver().viewport()
  assert_true(
    rect.w > 0.0 &&
    rect.h > 0.0 &&
    rect.x >= 0.0 &&
    rect.y >= 0.0 &&
    rect.x + rect.w <= width &&
    rect.y + rect.h <= height,
    msg="Field error extends beyond the viewport",
  )
  assert_true(owner.presented_rect.y + owner.presented_rect.h <= rect.y)
  guard @transport.parse_body(self.app.ctl.state_json())
    is Parsed(Object(state)) else {
    fail("missing TaskDesk state")
  }
  for key in ["status_line", "banner"] {
    guard state.get(key) is Some(String(text)) &&
      self.find_text(text) is Some(bar) else {
      fail("missing status bar: \{key}")
    }
    assert_true(
      rect.y + rect.h <= bar.presented_rect.y,
      msg="Field error overlaps " + key,
    )
  }
}

///|
fn Rig::assert_no_visible_errors(self : Rig) -> Unit raise {
  self.wait("the error rows to be hidden", 5_000UL, () => {
    let packet = self.focus_packet()
    !packet.nodes
    .iter()
    .any(node => node.role is ErrorMessage && node.rect.h > 0.0)
  })
}

///|
fn Rig::scenario_review(self : Rig) -> Unit raise {
  let target = self.row("B3 Review target")
  if !target.needs_review {
    fail("the review target must start with needs_review=true")
  }
  self.select(target.id)
  self.wait("the check box to show needs_review", 5_000UL, () => {
    self.field_after("Needs review").text == "[x]"
  })
  self.set_value(self.field_after("Status"), "done")
  self.wait("status=done in the draft", 5_000UL, () => {
    self.field("/status") == "done"
  })
  self.press("Save Task")
  self.wait("the 422 field error", 15_000UL, () => {
    self.status().field_errors.iter().any(e => e.0 == "/needs_review")
  })
  // The accepted frame's NBAX v5 packet marks the check box, and only it.
  let mut decoded : @host.DecodedNbax? = None
  self.wait("an NBAX v5 packet with the invalid check box", 5_000UL, () => {
    match self.win.ax_bytes {
      Some(bytes) =>
        match @host.decode_nbax_v5(bytes) {
          Ok(d) => {
            decoded = Some(d)
            d.nodes.iter().any(n => (n.flags & FLAG_INVALID) != 0U)
          }
          Err(_) => false
        }
      None => false
    }
  })
  let d = decoded.unwrap()
  let invalid = d.nodes.filter(n => (n.flags & FLAG_INVALID) != 0U)
  let checkbox = invalid.iter().all(n => n.role is CheckBox(_))
  if invalid.length() != 1 || !checkbox {
    fail(
      "NBAX v5: \{invalid.length()} invalid nodes, check box only: \{checkbox}",
    )
  }
  self.assert_inline_error(
    "Task '\{target.id}' still needs review and cannot be marked done.",
    "Needs review",
  )
  say("B3_S3", {
    "task": Json::string(target.id),
    "field_errors": Json::array(
      self.status().field_errors.map(e => Json::string(e.0 + " " + e.1)),
    ),
    "nbax_invalid_nodes": Json::number(invalid.length().to_double()),
    "nbax_invalid_role": Json::string("CheckBox"),
    "nbax_flags": Json::number(
      invalid[0].flags.reinterpret_as_int().to_double(),
    ),
    "nbax_frame": Json::number(d.frame_id.reinterpret_as_int().to_double()),
  })
  self.click(self.field_after("Needs review"))
  self.assert_no_visible_errors()
  self.press("+ New Task")
  self.set_value(self.field_after("Title (3–120 characters)"), "ab")
  self.press("Create Task (POST)")
  self.assert_inline_error(
    "Use 3 to 120 characters.", "Title (3–120 characters)",
  )
  self.set_value(self.field_after("Title (3–120 characters)"), "Valid title")
  self.assert_no_visible_errors()
  self.press("Back to Edit")
  say("B3_INLINE_VALIDATION", { "review_and_title_fit": Json::boolean(true) })
}

///|
fn Rig::scenario_replay(self : Rig) -> Unit raise {
  let target = self.row("B3 Drop target")
  self.select(target.id)
  let title = "丢响应重放 Replay \{self.nonce}"
  self.set_value(self.field_after("Title"), title)
  let secret = "audit-drop-\{self.nonce}"
  self.set_value(self.field_after("Audit note"), secret)
  self.wait("the drop target draft", 5_000UL, () => {
    self.status().dirty && self.status().secret_has_value
  })
  let armed = self.admin_call(Post, "/__drop_next")
  if armed != 200 {
    fail("the drop proxy refused to arm (HTTP \{armed})")
  }
  self.wait_recovery_turn(
    "frozen",
    30_000UL,
    () => self.status().frozen_intent >= 0,
    ["Replay Same Key", "Reconcile Read", "Mark Reconciled", "Abandon"],
  )
  let hidden = self.assert_secret_hidden(secret)
  let frozen = self.status()
  // The frozen write pins the form to its task: picking another row is
  // refused, and the pane keeps naming the task a replay would write.
  guard self.app.ctl.feed().rows().iter().find_first(r => r.id != target.id)
    is Some(other) else {
    fail("no other task to click")
  }
  let logged = self.app.bundle.log.length()
  self.click_row(other.id)
  for _ in 0..<4 {
    self.step()
  }
  let log = self.app.bundle.log
  guard log.length() > logged &&
    log[logged].action == "select_task" &&
    log[logged].payload == other.id else {
    fail("the click on \{other.id} did not reach script as select_task")
  }
  let form_task = self.app.ctl.forms().task_of(self.edit_form())
  let selected = self.app.ctl.selected()
  if form_task != target.id ||
    selected != target.id ||
    self.find_text(target.id) is None ||
    self.find_text(other.id) is Some(_) {
    fail(
      "a frozen write let the selection move: form=\{form_task} selected=\{selected}",
    )
  }
  say("B3_S4_PINNED", {
    "task": Json::string(target.id),
    "clicked": Json::string(other.id),
    "selected": Json::string(selected),
    "form_task": Json::string(form_task),
  })
  say("B3_AWAIT_RESTART", {
    "task": Json::string(target.id),
    "revision_before": Json::number(target.revision.to_double()),
    "frozen_key_masked": Json::string(frozen.frozen_key),
    "secret_hidden": hidden,
  })
  let mut gate = 0
  let deadline = now_ms() + 180_000UL
  while gate != 200 && now_ms() < deadline {
    gate = self.admin_call(Get, "/__gate")
    let pause = now_ms() + 250UL
    while now_ms() < pause {
      self.step()
    }
  }
  if gate != 200 {
    fail("the harness never reopened the drop proxy's gate")
  }
  self.wait("the change stream to reconnect", 60_000UL, () => {
    self.app.sse.is_live()
  })
  self.press("Replay Same Key")
  self.wait("the replay to settle", 30_000UL, () => {
    let st = self.status()
    st.frozen_intent < 0 && !st.in_flight && !st.dirty
  })
  self.wait("the replayed title in the list", 15_000UL, () => {
    self.row_by_id(target.id) is Some(row) && row.title == title
  })
  let after = self.row_by_id(target.id).unwrap()
  say("B3_S4_REPLAYED", {
    "task": Json::string(target.id),
    "title": Json::string(after.title),
    "revision_after": Json::number(after.revision.to_double()),
    "secret_has_value": Json::boolean(self.status().secret_has_value),
    "secret_hidden": hidden,
  })
}

///|
const S5_ROUNDS : Int32 = 1000

///|
fn Rig::scenario_sandbox(self : Rig) -> Unit raise {
  let baseline = @quickjs.live_bytes_total()
  let probes : Array[(String, String, @quickjs.JsFault)] = [
    ("loop", "for (;;) {}", TimedOut),
    (
      "valueOf",
      "const o = { valueOf() { for (;;) {} } }; for (;;) { try { +o; } catch (e) {} }",
      TimedOut,
    ),
    (
      "oom",
      "const keep = []; for (;;) keep.push(new Array(65536).fill(keep.length));",
      OutOfMemory,
    ),
    (
      "swallowed_oom",
      "const keep = []; for (;;) { try { keep.push('x'.repeat(1 << 16) + keep.length); } catch (e) {} }",
      OutOfMemory,
    ),
  ]
  let results : Map[String, Json] = Map([])
  for probe in probes {
    let (name, src, expected) = probe
    let rt = @quickjs.JsRuntime::new()
    let started = @mac.host_now_ns()
    let fault = try rt.eval_module(src, "\{name}.js") catch {
      @quickjs.JsError(f, _) => Some(f)
    } noraise {
      _ => None
    }
    let ms = (@mac.host_now_ns() - started).to_double() / 1_000_000.0
    let peak = rt.peak_bytes()
    let tripped = rt.oom_tripped()
    rt.dispose() |> ignore
    if fault != Some(expected) {
      fail("sandbox probe \{name}: \{fault.map(fault_name).unwrap_or("none")}")
    }
    if expected is OutOfMemory && (!tripped || peak > 33_554_432L) {
      fail("sandbox probe \{name}: tripped=\{tripped} peak=\{peak}")
    }
    if expected is TimedOut && ms > 200.0 {
      fail("sandbox probe \{name} took \{ms} ms")
    }
    results[name] = {
      "fault": Json::string(fault_name(expected)),
      "ms": Json::number(ms),
      "peak_bytes": Json::number(peak.to_double()),
    }
    // The host stays responsive after each runaway script.
    let frames = self.mac.stat(0)
    self.app.host.driver().scene().mark_dirty(@engine.dirty_paint)
    self.step()
    if self.mac.stat(0) <= frames {
      fail("the host stopped presenting after the \{name} probe")
    }
  }
  if @quickjs.live_bytes_total() != baseline {
    fail("a sandbox probe leaked \{@quickjs.live_bytes_total() - baseline} B")
  }
  // 1,000 mount/frame/dispose rounds of the real bundle on its own host.
  let host = @runtime_abi.RuntimeHost::new(
    @signal.SceneDriver::new(
      @signal.Graph::new(),
      viewport_w=900.0,
      viewport_h=600.0,
    ),
    @runtime_abi.HostConfig::new(
      contract_version=@shared.CONTRACT_VERSION,
      contract_sha256=@shared.CONTRACT_SHA256,
      platform="macos",
      write_only_fields=@shared.write_only_fields(),
    ),
    forms=offline_forms(),
  )
  @shared.register_styles(host)
  let bundle = @quickjs.QuickJsBundle::from_file(host, self.args.bundle)
  if host.load(bundle, bundle.row_templates_json()) != 0 {
    fail("the sandbox host refused the bundle")
  }
  let shaper = @engine.DeterministicMetricsShaper::new()
  for round in 0..<S5_ROUNDS {
    if host.mount() != 0 {
      fail("mount round \{round} failed")
    }
    host.dispatch_pending() |> ignore
    host.drain(4) |> ignore
    guard host.flush(shaper) is Frame(_, Some(Accepted)) else {
      fail("round \{round} presented no frame")
    }
    if host.dispose(host.root_scope()) != 0 || host.live_handles() != 0 {
      fail("round \{round} left \{host.live_handles()} handles")
    }
  }
  bundle.runtime().run_gc()
  let live_before_close = bundle.runtime().live_bytes()
  let closed = host.close()
  if closed != @runtime_abi.OK {
    fail("closing the sandbox host returned \{closed}")
  }
  let leaked = @quickjs.live_bytes_total() - baseline
  if leaked != 0L || !bundle.is_closed() {
    fail("\{S5_ROUNDS} rounds leaked \{leaked} B")
  }
  say("B3_S5", {
    "probes": Json::object(results),
    "rounds": Json::number(S5_ROUNDS.to_double()),
    "live_bytes_before_close": Json::number(live_before_close.to_double()),
    "live_bytes_after_close": Json::number(leaked.to_double()),
    "memory_limit_bytes": Json::number(
      @quickjs.default_memory_limit_bytes.to_double(),
    ),
    "timeout_ms": Json::number(@quickjs.default_timeout_ms.to_double()),
  })
}

///|
fn fault_name(f : @quickjs.JsFault) -> String {
  match f {
    Threw => "Threw"
    Pending => "Pending"
    OutOfMemory => "OutOfMemory"
    UnhandledRejection => "UnhandledRejection"
    TimedOut => "TimedOut"
    Poisoned => "Poisoned"
    BadState => "BadState"
  }
}

///|
/// A `TaskForms` with no transport, for runs that never write.
fn offline_forms() -> @shared.TaskForms {
  let bridge = @runtime_bridge.RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="http://127.0.0.1",
      tenant="local",
      subject="sandbox",
    ),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="tsx-sandbox"),
    ),
  )
  @shared.register_taskdesk_ops(bridge) |> ignore
  @shared.TaskForms::new(bridge, clock=now_ms)
}

///|
fn Rig::scenario_draft_recovery(self : Rig) -> Unit raise {
  let base_title = self.field("/title")
  let draft = "DT2 colliding draft"
  self.set_value(self.field_after("Title"), draft)
  assert_eq(self.admin_call(Post, "/__collide"), 200)
  self.press("Save Task")
  self.wait("key collision", 15_000UL, () => {
    self.status().frozen_intent >= 0 &&
    self.find_text("Key collision.") is Some(node) &&
    node.presented_rect.h > 0.0
  })
  assert_false(
    self.find_text("Replay Same Key") is Some(node) &&
    node.presented_rect.h > 0.0,
  )
  self.press("Abandon")
  assert_eq(self.field("/title"), draft)
  self.press("Discard Draft")
  assert_eq(self.field("/title"), base_title)
  assert_false(self.status().dirty)
  self.press("Receipts")
  self.wait("receipt drawer", 5_000UL, () => {
    self
    .nodes()
    .iter()
    .any(node => node.text.has_prefix("#") && node.text.contains("tasks_update"))
  })
  self.press("Receipts")
  say("B3_DT2", { "collision_discard_receipts": Json::boolean(true) })
}

///|
fn Rig::scenario_list_shell(self : Rig) -> Unit raise {
  let ctl = self.app.ctl
  let title = "DT1 Created " + self.nonce
  self.press("+ New Task")
  self.set_value(self.field_after("Title (3–120 characters)"), title)
  self.set_value(self.field_after("Initial status"), "blocked")
  self.set_value(self.field_after("Priority (1 highest, 5 lowest)"), "2")
  self.set_value(
    self.field_after("Audit note (write-only)"),
    "audit-create-" + self.nonce,
  )
  self.press("Create Task (POST)")
  self.wait("created task receipt and refresh", 10_000UL, () => {
    ctl
    .feed()
    .rows()
    .iter()
    .any(row => row.title == title && row.id == ctl.selected())
  })
  let created = self.row(title)
  assert_eq(created.status, "blocked")
  assert_eq(created.priority, 2)
  self.set_value(self.field_after("Search title or ID"), created.id.to_upper())
  self.wait("search by ID in the list", 10_000UL, () => {
    self.list_node().vl_total_rows == 1
  })
  self.press("Open")
  self.wait("search combined with Open", 10_000UL, () => {
    self.list_node().vl_total_rows == 0
  })
  self.press("Blocked")
  self.wait("search combined with Blocked", 10_000UL, () => {
    self.list_node().vl_total_rows == 1
  })
  let scene = ctl.host().driver().scene()
  let search_label = self.find_text("Search title or ID").unwrap().id
  let original = scene.text_of(search_label).unwrap().1.color
  self.press("Dark")
  assert_true(scene.text_of(search_label).unwrap().1.color != original)
  self.press("Light")
  assert_eq(scene.text_of(search_label).unwrap().1.color, original)
  self.assert_list_shell_fits()
  let before = self.list_node().presented_rect.h
  self.send([Signal(1U, 0UL, ViewportChanged(1120, 480, 1.0))])
  self.wait("shorter list after window resize", 10_000UL, () => {
    self.list_node().presented_rect.h < before
  })
  self.assert_list_shell_fits()
  self.send([Signal(1U, 0UL, ViewportChanged(1120, 720, 1.0))])
  self.step()
  self.press("Delete Task")
  assert_true(ctl.feed().find(created.id) is Some(_))
  self.press("Cancel")
  assert_true(ctl.feed().find(created.id) is Some(_))
  self.press("Delete Task")
  self.press("Confirm Delete")
  self.wait("the deleted task to leave the list", 10_000UL, () => {
    ctl.feed().find(created.id) is None && ctl.selected() == ""
  })
  let loads = ctl.feed().loads()
  self.press("Refresh")
  self.wait("manual refresh", 10_000UL, () => ctl.feed().loads() > loads)
  say("B3_DT1", {
    "task": created.id,
    "search_filter_theme_delete_resize_refresh": true,
  })
}

///|
fn Rig::assert_list_shell_fits(self : Rig) -> Unit raise {
  let (width, height) = self.app.host.driver().viewport()
  let commands = self.find_text("Commands").unwrap().presented_rect
  guard @transport.parse_body(self.app.ctl.state_json())
    is Parsed(Object(state)) &&
    state.get("status_line") is Some(String(status)) &&
    self.find_text(status) is Some(footer_node) else {
    fail("status line is missing from the scene")
  }
  let footer = footer_node.presented_rect
  assert_true(
    commands.y + commands.h <= footer.y,
    msg="Commands overlaps the status line at height " + height.to_string(),
  )
  for rect in [commands, footer] {
    assert_true(
      rect.w > 0.0 &&
      rect.h > 0.0 &&
      rect.x >= 0.0 &&
      rect.y >= 0.0 &&
      rect.x + rect.w <= width &&
      rect.y + rect.h <= height,
      msg="List controls or status line extend beyond the viewport",
    )
  }
}

///|
fn Rig::new(args : Args, app : App) -> Rig {
  let win : RecorderWindow = {
    discards: 0,
    ax_bytes: None,
    ax_packets: 0,
    ime_text: "",
    ime_marked_len: 0,
  }
  {
    args,
    app,
    mac: @mac.SignalMacHost::new(
      app.host,
      win,
      width_pt=1120.0,
      height_pt=720.0,
    ),
    win,
    shaper: @engine.DeterministicMetricsShaper::new(),
    admin: @ob_macos.ClientPool::new(base_url=args.url),
    admin_ticket: 0,
    nonce: (@mac.host_now_ns() % 1_000_000UL).to_string(),
  }
}

///|
fn run_verify(args : Args) -> Bool raise {
  let app = App::new(args)
  defer app.dispose()
  let rig = Rig::new(args, app)
  defer rig.admin.dispose()
  rig.wait("the live list", 20_000UL, () => {
    let n = app.ctl.feed().rows().length()
    app.attached &&
    n > 0 &&
    rig.list_node().vl_total_rows == n &&
    app.sse.is_live()
  })
  rig.assert_no_visible_errors()
  say("B3_READY", {
    "rows": Json::number(app.ctl.feed().rows().length().to_double()),
    "list_h": Json::number(app.ctl.list_handle().to_double()),
    "contract": Json::string(@shared.CONTRACT_VERSION),
    "engine": Json::string(@quickjs.engine_version()),
    "db": Json::string(args.db),
    "server_bin": Json::string(args.server_bin),
    "nonce": Json::string(rig.nonce),
  })
  rig.scenario_rows()
  rig.scenario_idle_and_stress()
  let ime_task = rig.scenario_ime()
  rig.scenario_conflict(ime_task)
  rig.scenario_focus_keymap()
  rig.scenario_review()
  rig.scenario_replay()
  rig.scenario_draft_recovery()
  rig.scenario_list_shell()
  rig.scenario_sandbox()
  say("B3_PASS", {
    "accepted_frames": Json::number(rig.mac.stat(0).to_double()),
    "ax_packets": Json::number(rig.mac.stat(8).to_double()),
    "bundle_errors": Json::number(app.host.bundle_errors().0.to_double()),
  })
  true
}
