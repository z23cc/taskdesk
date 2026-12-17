///|
/// The bundle's mount, reduced to what the controller depends on: the one
/// `tasks_update` form, opened empty, and the task list.
priv struct MountBundle {
  host : Ref[@runtime_abi.RuntimeHost?]
  compose_op : String?
  mut list_h : Int32
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn load(_, _) {
  0
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn mount(self, scope, node) {
  guard self.host.val is Some(host) else { return -1 }
  for op in [EDIT_OP, CREATE_OP, DELETE_OP, SEARCH_OP] {
    let form = host.nb_rt_open_form(op, "", "{}")
    guard form > 0 else { return form }
    if self.compose_op == Some(op) {
      let pointer = if op == SEARCH_OP { "/query" } else { "/title" }
      guard host.nb_rt_bind_field(
          scope,
          node,
          form,
          pointer,
          @runtime_abi.WIDGET_TEXT,
        ) >
        0 else {
        return -1
      }
    }
  }
  for
    (key, style, label, action) in [
      (91, STYLE_SAVE_BUTTON, "Save Task", "submit_edit"),
      (92, STYLE_CREATE_BUTTON, "Create Task (POST)", "submit_create"),
    ] {
    let button = host.nb_rt_create_text(scope, node, key, 0, label, style)
    guard host.nb_rt_register_action(scope, button, action) > 0 else {
      return -1
    }
  }
  guard host.nb_rt_create_text(scope, node, 8, 0, "Select a task", 24) > 0 else {
    return -1
  }
  self.list_h = host.nb_rt_mount_vlist(scope, node, 7, 0, "task_row", 400.0)
  guard self.list_h > 0 else { return self.list_h }
  0
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn dispatch(_, _, _, _) {
  0
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn flush(_) {
  0
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn drain(_, _) {
  0
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn dispose(_, _) {
  0
}

///|
impl @runtime_abi.BundlePort for MountBundle with fn close(_) {
  0
}

///|
let row_templates : String =
  #|{"version":1,"contract_version":"TaskDesk@0.1.0","templates":[
  #|{"id":"task_row","row_height_pt":44,"style_id":1,"selected_style_id":2,
  #|"on_click_action":"select_task","slots":[{"slot_id":"primary",
  #|"field":"title","style_id":10,"kind":"text","fallback":""}]}]}

///|
priv struct Rig {
  ctl : SliceController
  port : &@runtime_abi.FormPort
  form : Int32
  bridge_wire : ScriptedTransport
  list_wire : ScriptedTransport
  mut now : UInt64
}

///|
/// A mounted controller whose list has landed once with `rows`.
fn Rig::new(rows : Array[TaskRow], compose_op? : String) -> Rig raise {
  let bridge = @runtime_bridge.RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="taskdesk-test",
      tenant="local",
      subject="human-alice",
    ),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="test-controller-key"),
    ),
  )
  assert_eq(register_taskdesk_ops(bridge), 0)
  let forms = TaskForms::new(bridge, clock=() => 0UL)
  let host = @runtime_abi.RuntimeHost::new(
    @signal.SceneDriver::new(@signal.Graph::new()),
    @runtime_abi.HostConfig::new(
      contract_version=CONTRACT_VERSION,
      contract_sha256=CONTRACT_SHA256,
      platform="test",
      write_only_fields=write_only_fields(),
    ),
    forms~,
  )
  register_styles(host)
  let bundle = { host: Ref(Some(host)), compose_op, list_h: 0, }
  assert_eq(host.load(bundle, row_templates), 0)
  assert_eq(host.mount(), 0)
  let ctl = SliceController::new(
    host,
    forms,
    TaskListFeed::new(credentials=@transport.Credentials::none()),
  )
  ctl.on_mounted()
  assert_eq(ctl.list_handle(), bundle.list_h)
  let rig = {
    ctl,
    port: forms,
    form: ctl.edit_form(),
    bridge_wire: ScriptedTransport::new(),
    list_wire: ScriptedTransport::new(),
    now: 0UL,
  }
  assert_true(rig.form > 0)
  rig.list_lands(rows)
  rig
}

///|
fn Rig::tick(self : Rig) -> Unit {
  self.ctl_turn() |> ignore
}

///|
fn Rig::ctl_turn(self : Rig) -> Bool {
  self.now = self.now + 1UL
  self.ctl.tick(self.bridge_wire, self.list_wire, self.now)
}

///|
/// Runs the list read owed now, answered with `rows`.
fn Rig::list_lands(self : Rig, rows : Array[TaskRow]) -> Unit raise {
  let before = self.list_wire.requests.length()
  self.tick()
  assert_eq(self.list_wire.requests.length(), before + 1)
  self.list_wire.reply(
    @transport.FakeReply::ok({ "items": Json::array(rows.map(task_json)) }),
  )
  self.tick()
  assert_false(self.ctl.feed().active())
}

///|
fn second_fixture() -> TaskRow {
  {
    ..task_fixture(),
    id: "tsk_second",
    title: "第二项 second",
    priority: 4,
    revision: 3,
  }
}

///|
test "selecting another row while a save is in flight or frozen keeps the pane on the saving task" {
  let first = task_fixture()
  let second = second_fixture()
  let rig = Rig::new([first, second])
  rig.ctl.on_selected(first.id)
  assert_eq(rig.ctl.selected(), first.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), first.id)

  rig.port.write_field(rig.form, "/title", "Saving on first")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  assert_true(rig.port.status(rig.form).in_flight)
  rig.ctl.on_selected(second.id)
  assert_eq(rig.ctl.selected(), first.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), first.id)
  rig.ctl.on_selected("syn-3")
  assert_eq(rig.ctl.selected(), first.id)

  rig.bridge_wire.completion = Some(Err(Lost(reason="connection dropped")))
  rig.tick()
  assert_true(rig.port.status(rig.form).frozen_intent >= 0)
  rig.ctl.on_selected(second.id)
  assert_eq(rig.ctl.selected(), first.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), first.id)
  assert_true(rig.ctl.state_json().contains("\"retarget_refusals\":3"))

  let frozen = rig.port.status(rig.form).frozen_intent
  assert_eq(rig.port.resolve_frozen(frozen, 1), 0)
  rig.bridge_wire.reply(
    @transport.FakeReply::ok(
      task_json({ ..first, title: "Saving on first", revision: 2, }),
    ),
  )
  rig.tick()
  assert_false(rig.port.status(rig.form).in_flight)
  for sent in rig.bridge_wire.requests {
    assert_eq(sent.1.path, "/tasks/tsk_first")
  }
  rig.ctl.on_selected(second.id)
  assert_eq(rig.ctl.selected(), second.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), second.id)
}

///|
test "a clean form follows newer list reads; a dirty or older one is kept" {
  let first = task_fixture()
  let rig = Rig::new([first])
  rig.ctl.on_selected(first.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), first.title)

  rig.ctl.on_change_event("1")
  rig.list_lands([
    {
      ..first,
      title: "服务器 changed",
      status: "blocked",
      priority: 5,
      needs_review: true,
      revision: 2,
    },
  ])
  assert_eq(rig.port.read_field(rig.form, "/title"), "服务器 changed")
  assert_eq(rig.port.read_field(rig.form, "/status"), "blocked")
  assert_eq(rig.port.read_field(rig.form, "/priority"), "5")
  assert_eq(rig.port.read_field(rig.form, "/needs_review"), "true")
  assert_eq(rig.port.read_field(rig.form, "/expected_revision"), "2")
  assert_false(rig.port.status(rig.form).dirty)
  // Once caught up, ticks leave the form alone: no reopen per tick.
  let settled = rig.ctl.forms().bridge_h(rig.form)
  for _ in 0..<4 {
    rig.tick()
  }
  assert_eq(rig.ctl.forms().bridge_h(rig.form), settled)

  rig.ctl.on_change_event("2")
  rig.list_lands([{ ..first, title: "older read", revision: 1, }])
  assert_eq(rig.port.read_field(rig.form, "/title"), "服务器 changed")
  assert_eq(rig.port.read_field(rig.form, "/expected_revision"), "2")

  rig.port.write_field(rig.form, "/title", "mine")
  rig.ctl.on_change_event("3")
  rig.list_lands([{ ..first, title: "other writer", revision: 3, }])
  assert_eq(rig.port.read_field(rig.form, "/title"), "mine")
  assert_eq(rig.port.read_field(rig.form, "/expected_revision"), "2")
  assert_true(rig.port.status(rig.form).dirty)
}

///|
test "re-selecting the shown task reloads it from a newer list read" {
  let first = task_fixture()
  let rig = Rig::new([first])
  rig.ctl.on_selected(first.id)
  rig.port.write_field(rig.form, "/title", "typed")
  rig.ctl.on_change_event("1")
  rig.list_lands([{ ..first, title: "newer", revision: 2, }])
  assert_eq(rig.port.read_field(rig.form, "/title"), "typed")
  // The draft is dropped back to the older read; picking the task again
  // brings in the newer one without waiting for the next tick.
  assert_true(rig.ctl.forms().retarget(rig.form, first))
  assert_eq(rig.port.read_field(rig.form, "/title"), first.title)
  rig.ctl.on_selected(first.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), "newer")
  assert_eq(rig.port.read_field(rig.form, "/expected_revision"), "2")
}

///|
test "a saved task is not reverted by switching away and back" {
  let first = task_fixture()
  let second = second_fixture()
  let rig = Rig::new([first, second])
  rig.ctl.on_selected(first.id)
  rig.port.write_field(rig.form, "/title", "Saved title")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::ok(
      task_json({ ..first, title: "Saved title", revision: 2, }),
    ),
  )
  rig.tick()
  assert_eq(rig.port.status(rig.form), @runtime_abi.FormStatus::idle())
  // The settled save re-reads the list without any change event.
  assert_true(rig.ctl.feed().active())
  rig.list_wire.reply(
    @transport.FakeReply::ok({
      "items": Json::array(
        [{ ..first, title: "Saved title", revision: 2, }, second].map(task_json),
      ),
    }),
  )
  rig.tick()
  rig.ctl.on_selected(second.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), second.title)
  rig.ctl.on_selected(first.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), "Saved title")
  assert_eq(rig.port.read_field(rig.form, "/expected_revision"), "2")
}

///|
test "a stress row cannot take selection from a dirty task draft" {
  let first = task_fixture()
  let rig = Rig::new([first])
  let host = rig.ctl.host()
  let list = rig.ctl.list_handle()
  let shaper = @engine.DeterministicMetricsShaper::new()
  rig.ctl.on_selected(first.id)
  rig.port.write_field(rig.form, "/title", "unsaved title")
  rig.ctl.on_stress(true)
  // Keep both keys on screen so the list's selection paint can be checked.
  let rows = Json::array([
    task_json(first),
    { "id": "syn-3", "title": "Synthetic" },
  ])
  assert_eq(host.nb_rt_vlist_set_rows_json(list, rows.stringify()), 0)
  assert_eq(host.nb_rt_vlist_set_selected(list, first.id), 0)
  host.flush(shaper) |> ignore
  let scene = host.driver().scene()
  let row = scene.children_ids(scene.find_by_key(7UL))[0]
  let selected_paint = scene.resolved_paint(row).unwrap().bg
  assert_eq(selected_paint, @nb.Color::rgb(219, 234, 254))

  assert_eq(host.nb_rt_vlist_set_selected(list, "syn-3"), 0)
  host.flush(shaper) |> ignore
  assert_false(
    scene.resolved_paint(row) is Some(paint) && paint.bg == selected_paint,
  )
  rig.ctl.on_selected("syn-3")
  host.flush(shaper) |> ignore
  assert_eq(scene.resolved_paint(row).unwrap().bg, selected_paint)
  assert_eq(rig.ctl.selected(), first.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), first.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), "unsaved title")
  assert_true(rig.port.status(rig.form).dirty)
}

///|
test "a clean task draft clears on a stress row and Save is a no-op" {
  let first = task_fixture()
  let rig = Rig::new([first])
  rig.ctl.on_selected(first.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), first.id)
  assert_false(rig.port.status(rig.form).dirty)
  rig.ctl.on_stress(true)
  rig.ctl.on_selected("syn-3")
  assert_eq(rig.ctl.selected(), "syn-3")
  assert_eq(rig.ctl.forms().task_of(rig.form), "")
  assert_eq(rig.port.read_field(rig.form, "/title"), "")
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  assert_true(rig.bridge_wire.requests.is_empty())
}

///|
test "a vanished live row clears the draft, updates the pane and makes Save a no-op" {
  let first = task_fixture()
  let rig = Rig::new([first])
  rig.ctl.on_selected(first.id)
  rig.port.write_field(rig.form, "/title", "unsaved title")
  assert_true(rig.port.status(rig.form).dirty)
  rig.ctl.on_selected("tsk_missing")
  let host = rig.ctl.host()
  let shaper = @engine.DeterministicMetricsShaper::new()
  host.flush(shaper) |> ignore
  let nodes = host.driver().scene().collect_ax_scene_nodes()
  assert_true(nodes.iter().any(n => n.text == "tsk_missing · no task to edit"))
  assert_eq(rig.ctl.selected(), "tsk_missing")
  assert_eq(rig.ctl.forms().task_of(rig.form), "")
  assert_eq(rig.port.read_field(rig.form, "/title"), "")
  assert_false(rig.port.status(rig.form).dirty)
  let counters = host.bundle_errors()
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  assert_true(rig.bridge_wire.requests.is_empty())
  assert_eq(host.bundle_errors(), counters)
}

///|
test "a real row dispatched in the stress toggle batch cannot take a dirty draft" {
  let first = task_fixture()
  let second = second_fixture()
  let rig = Rig::new([first, second])
  rig.ctl.on_selected(first.id)
  rig.port.write_field(rig.form, "/title", "unsaved before stress")
  rig.ctl.on_stress(true)
  rig.ctl.on_selected(second.id)
  assert_eq(rig.ctl.selected(), first.id)
  assert_eq(rig.ctl.forms().task_of(rig.form), first.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), "unsaved before stress")
  assert_true(rig.port.status(rig.form).dirty)
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  guard rig.bridge_wire.requests is [(_, request)] else {
    fail("expected exactly one PATCH for the retained draft")
  }
  assert_true(request.verb is Patch)
  assert_eq(request.path, "/tasks/tsk_first")
}

///|
test "typing on an empty stress form cannot block the next synthetic selection" {
  let rig = Rig::new([task_fixture()])
  rig.ctl.on_stress(true)
  for key in ["syn-3", "syn-4", "syn-5"] {
    rig.ctl.on_selected(key)
    assert_eq(rig.ctl.selected(), key)
    assert_eq(rig.ctl.forms().task_of(rig.form), "")
    rig.port.write_field(rig.form, "/title", "unbound edit")
  }
}

///|
test "the controller wants an immediate tick when a list read or row delivery is ready" {
  let rig = Rig::new([task_fixture()])
  assert_false(rig.ctl.needs_immediate_tick(rig.now))
  assert_eq(rig.ctl.next_retry_in_ms(rig.now), -1)
  rig.ctl.feed().request()
  assert_true(rig.ctl.needs_immediate_tick(rig.now))
  rig.tick()
  assert_false(rig.ctl.needs_immediate_tick(rig.now))
  assert_eq(rig.ctl.next_retry_in_ms(rig.now), -1)
  rig.list_wire.completion = Some(Err(NotSent(reason="transient read failure")))
  rig.tick()
  assert_false(rig.ctl.needs_immediate_tick(rig.now + 249UL))
  assert_eq(rig.ctl.next_retry_in_ms(rig.now + 249UL), 1)
  assert_true(rig.ctl.needs_immediate_tick(rig.now + 250UL))
  assert_eq(rig.ctl.next_retry_in_ms(rig.now + 250UL), -1)

  // Beginning a fresh turn after stress mode may owe just a list repaint.
  let settled = Rig::new([task_fixture()])
  settled.ctl.on_stress(true)
  assert_false(settled.ctl.needs_immediate_tick(settled.now))
  settled.ctl.on_stress(false)
  assert_true(settled.ctl.needs_immediate_tick(settled.now))
  assert_true(settled.ctl_turn())
  assert_false(settled.ctl.needs_immediate_tick(settled.now))
}

///|
test "a lost reply alone makes the controller tick request a frame" {
  let first = task_fixture()
  let rig = Rig::new([first])
  rig.ctl.on_selected(first.id)
  rig.port.write_field(rig.form, "/title", "draft awaiting reply")
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  assert_false(rig.ctl_turn())
  assert_true(rig.port.status(rig.form).in_flight)
  rig.bridge_wire.completion = Some(Err(Lost(reason="connection dropped")))
  assert_true(rig.ctl_turn())
  assert_true(rig.port.status(rig.form).frozen_intent >= 0)
  assert_false(rig.ctl_turn())
}

///|
test "search matches trimmed title or ID with the selected status filter" {
  let first = task_fixture()
  let second = { ..second_fixture(), status: "blocked", }
  let rig = Rig::new([first, second])
  let search = rig.ctl.forms.search_form
  rig.port.write_field(search, "/query", "  SECOND  ")
  rig.tick()
  assert_eq(rig.ctl.filtered_rows(), [second])
  rig.ctl.on_shell_action("filter_open")
  assert_eq(rig.ctl.filtered_rows(), [])
  rig.ctl.on_shell_action("filter_blocked")
  assert_eq(rig.ctl.filtered_rows(), [second])
  rig.port.write_field(search, "/query", first.id.to_upper())
  rig.tick()
  assert_eq(rig.ctl.filtered_rows(), [])
  rig.ctl.on_shell_action("filter_all")
  assert_eq(rig.ctl.filtered_rows(), [first])
  assert_eq(rig.ctl.feed().rows(), [first, second])
  assert_eq(rig.list_wire.requests.length(), 1)
}

///|
test "delete requires confirmation and uses the selected task's revision" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.ctl.on_shell_action("confirm_delete")
  rig.ctl.on_shell_action("ask_delete")
  rig.tick()
  assert_eq(rig.ctl.shell.confirming, Some(row.id))
  assert_eq(rig.bridge_wire.requests.length(), 0)
  rig.ctl.on_shell_action("cancel_delete")
  rig.ctl.on_shell_action("confirm_delete")
  rig.tick()
  assert_eq(rig.bridge_wire.requests.length(), 0)
  rig.ctl.on_shell_action("ask_delete")
  rig.ctl.on_shell_action("confirm_delete")
  rig.tick()
  let request = rig.bridge_wire.requests[0].1
  assert_true(request.verb is Delete)
  assert_eq(
    request.path,
    "/tasks/" + row.id + "?expected_revision=" + row.revision.to_string(),
  )
  assert_true(request.body is None)
  rig.bridge_wire.reply(
    @transport.FakeReply::ok({
      "deleted_id": row.id,
      "final_revision": row.revision,
    }),
  )
  rig.tick()
  assert_eq(rig.ctl.selected(), "")
  assert_true(rig.ctl.status_line().has_prefix("Deleted " + row.id))
}

///|
test "create submits the five fields and preserves a dirty edit on a receipt" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Unsaved edit")
  rig.ctl.on_shell_action("new_task")
  let create = rig.ctl.operation_form(CREATE_OP)
  assert_eq(rig.port.read_field(create, "/priority"), "3")
  rig.port.write_field(create, "/title", "Created task")
  rig.port.write_field(create, "/status", "blocked")
  rig.port.write_field(create, "/priority", "2")
  rig.port.write_field(create, "/needs_review", "true")
  set_audit_note(rig.port, create, rig.ctl.host().driver(), "create-audit-test")
  rig.ctl.on_shell_action("submit_create")
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  assert_eq(rig.bridge_wire.requests.length(), 1)
  let request = rig.bridge_wire.requests[0].1
  assert_true(request.verb is Post)
  assert_eq(request.path, "/tasks")
  assert_eq(
    request.body,
    Some(
      Json::object({
        "title": "Created task",
        "status": "blocked",
        "priority": 2,
        "needs_review": true,
        "audit_note": "create-audit-test",
      }),
    ),
  )
  let created = { ..row, id: "tsk_created", title: "Created task", }
  rig.bridge_wire.reply(
    @transport.FakeReply::ok(task_json(created), status=201),
  )
  rig.tick()
  assert_eq(rig.ctl.selected(), row.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), "Unsaved edit")
  assert_true(rig.port.status(rig.form).dirty)
  assert_eq(rig.port.read_field(create, "/title"), "")
  assert_false(rig.port.status(create).secret_has_value)
  assert_true(rig.ctl.status_line().has_prefix("Created " + created.id))
}

///|
test "copy sends the quoted STDIO command and reports its result" {
  let rig = Rig::new([task_fixture()])
  let copied = Ref("")
  let copy = (command : String, done : (Bool) -> Unit) => {
    copied.val = command
    done(true)
  }
  rig.ctl.configure_mcp("/a path/taskdesk", "", copy)
  rig.ctl.on_shell_action("copy_mcp")
  assert_eq(copied.val, "")
  rig.ctl.configure_mcp("/a path/taskdesk", "/data/it's.db", copy)
  rig.ctl.on_shell_action("copy_mcp")
  assert_eq(
    copied.val,
    "'/a path/taskdesk' --stdio --db '/data/it'\\''s.db' --subject agent-stdio",
  )
  assert_eq(rig.ctl.status_line(), "Copied to the clipboard: " + copied.val)
  rig.ctl.configure_mcp("/a path/taskdesk", "/data/it's.db", (_, done) => {
    done(false)
  })
  rig.ctl.on_shell_action("copy_mcp")
  assert_eq(
    rig.ctl.status_line(),
    "Could not reach the clipboard; the command is " + copied.val,
  )
}

///|
test "create receipt leaves post-submit input and the create pane in place" {
  let rig = Rig::new([task_fixture()])
  rig.ctl.on_shell_action("new_task")
  let create = rig.ctl.operation_form(CREATE_OP)
  rig.port.write_field(create, "/title", "First title")
  rig.ctl.on_shell_action("submit_create")
  rig.tick()
  assert_true(rig.port.status(create).in_flight)
  rig.port.write_field(create, "/title", "Next draft")
  let created = {
    ..task_fixture(),
    id: "tsk_first_write",
    title: "First title",
  }
  rig.bridge_wire.reply(
    @transport.FakeReply::ok(task_json(created), status=201),
  )
  rig.tick()
  assert_eq(rig.port.read_field(create, "/title"), "Next draft")
  assert_true(rig.port.status(create).dirty)
  assert_true(rig.ctl.shell.creating)
  assert_eq(rig.ctl.selected(), "")
  assert_true(rig.ctl.status_line().has_prefix("Created " + created.id))
}

///|
test "resolving a create without a receipt clears the pending footer and keeps the draft" {
  for
    (action, footer) in [
      ("mark_reconciled", "Marked the write reconciled"),
      ("abandon_frozen", "Abandoned the write"),
    ] {
    let rig = Rig::new([task_fixture()])
    rig.ctl.on_shell_action("new_task")
    let create = rig.ctl.operation_form(CREATE_OP)
    rig.port.write_field(create, "/title", "Created task")
    rig.ctl.on_shell_action("submit_create")
    rig.tick()
    rig.bridge_wire.completion = Some(Err(Lost(reason="connection dropped")))
    rig.tick()
    assert_true(rig.ctl.shell.pending.contains(create))
    assert_true(rig.port.status(create).frozen_intent >= 0)
    rig.ctl.on_shell_action(action)
    rig.tick()
    assert_false(rig.ctl.shell.pending.contains(create))
    assert_false(rig.port.status(create).in_flight)
    assert_true(rig.port.status(create).frozen_intent < 0)
    assert_eq(rig.ctl.status_line(), footer)
    assert_eq(rig.port.read_field(create, "/title"), "Created task")
  }
}

///|
test "a private-only create error shows a complete rejection message" {
  let rig = Rig::new([task_fixture()])
  rig.ctl.on_shell_action("new_task")
  let create = rig.ctl.operation_form(CREATE_OP)
  rig.port.write_field(create, "/title", "Created task")
  set_audit_note(rig.port, create, rig.ctl.host().driver(), "TEST-ONLY")
  rig.ctl.on_shell_action("submit_create")
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::field_errors(
      [{ pointer: "/audit_note", code: "TEST-ONLY", message: "TEST-ONLY", }],
      code="TEST-ONLY",
    ),
  )
  rig.tick()
  assert_false(rig.ctl.shell.pending.contains(create))
  assert_eq(rig.ctl.status_line(), "Server rejected the write")
}

///|
test "create receipt distinguishes search, edit and create composition" {
  let previous = task_fixture()
  let created = { ..previous, id: "tsk_new", title: "First title", }
  for op in [SEARCH_OP, EDIT_OP, CREATE_OP] {
    let rig = Rig::new([previous], compose_op=op)
    let host = rig.ctl.host()
    let driver = host.driver()
    let scene = driver.scene()
    let shaper = @engine.DeterministicMetricsShaper::new()
    rig.ctl.on_selected(previous.id)
    rig.ctl.on_shell_action("new_task")
    let create = rig.ctl.operation_form(CREATE_OP)
    if op == CREATE_OP {
      host.flush(shaper) |> ignore
      let field = scene.children_ids(scene.root_id())[0]
      let r = scene.abs_rect(field).unwrap()
      driver.push_pointer(r.x + 1.0, r.y + 1.0, Down)
      driver.push_pointer(r.x + 1.0, r.y + 1.0, Up)
      assert_true(driver.push_key(@signal.KeyInput::text(created.title)) is L1)
      assert_eq(host.dispatch_pending(), 0)
      assert_eq(rig.port.read_field(create, "/title"), created.title)
    } else {
      rig.port.write_field(create, "/title", created.title)
    }
    rig.ctl.on_shell_action("submit_create")
    rig.tick()
    assert_true(rig.port.status(create).in_flight)
    if op == EDIT_OP {
      rig.ctl.on_shell_action("back_to_edit")
    }
    host.flush(shaper) |> ignore
    let field = scene.children_ids(scene.root_id())[0]
    let r = scene.abs_rect(field).unwrap()
    driver.push_pointer(r.x + 1.0, r.y + 1.0, Down)
    driver.push_pointer(r.x + 1.0, r.y + 1.0, Up)
    assert_eq(scene.focused_id(), field)
    let session = driver.ime_session()
    assert_true(driver.push_ime_marked("ni", session~))
    assert_eq(host.dispatch_pending(), 0)
    assert_eq(
      host.composing_form(),
      Some(
        if op == SEARCH_OP {
          rig.ctl.forms.search_form
        } else {
          rig.ctl.operation_form(op)
        },
      ),
    )
    rig.bridge_wire.reply(
      @transport.FakeReply::ok(task_json(created), status=201),
    )
    rig.tick()
    assert_eq(driver.ime_session(), session, msg=op)
    assert_true(driver.ime_model().unwrap().marked_start >= 0)
    assert_eq(
      rig.port.read_field(create, "/title"),
      if op == CREATE_OP {
        created.title
      } else {
        ""
      },
    )
    assert_eq(
      rig.ctl.selected(),
      if op == SEARCH_OP {
        created.id
      } else {
        previous.id
      },
    )
    assert_eq(rig.ctl.shell.creating, op == CREATE_OP)
    assert_true(driver.push_ime_commit("你", session~))
    assert_eq(host.dispatch_pending(), 0)
    match op {
      SEARCH_OP => assert_eq(rig.ctl.forms.search(), "你")
      EDIT_OP =>
        assert_true(rig.port.read_field(rig.form, "/title").contains("你"))
      _ => assert_true(rig.port.read_field(create, "/title").contains("你"))
    }
  }
}

///|
test "one in-flight or frozen write disables both submit buttons and explains the lock" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.ctl.on_shell_action("new_task")
  let create = rig.ctl.operation_form(CREATE_OP)
  rig.port.write_field(create, "/title", "Create before saving")
  rig.ctl.on_shell_action("submit_create")
  rig.tick()
  let scene = rig.ctl.host().driver().scene()
  let disabled = key => {
    (scene.control_flags_of(scene.find_by_key(key)) & @engine.ctrl_disabled) !=
    0U
  }
  assert_true(disabled(91UL) && disabled(92UL))
  assert_true(rig.ctl.status_line().contains("Create task is in flight"))
  rig.ctl.on_shell_action("back_to_edit")
  rig.port.write_field(rig.form, "/title", "Unsaved edit")
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  assert_eq(rig.bridge_wire.requests.length(), 1)
  rig.bridge_wire.completion = Some(Err(Lost(reason="connection closed")))
  rig.tick()
  assert_true(disabled(91UL) && disabled(92UL))
  assert_true(rig.ctl.status_line().contains("Create task is frozen"))
  rig.ctl.on_shell_action("new_task")
  rig.ctl.on_shell_action("submit_create")
  assert_true(rig.ctl.status_line().contains("Create task is frozen"))
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  assert_eq(rig.bridge_wire.requests.length(), 1)
  assert_eq(rig.port.read_field(rig.form, "/title"), "Unsaved edit")
  rig.ctl.on_shell_action("abandon_frozen")
  rig.tick()
  assert_false(disabled(91UL) || disabled(92UL))
  assert_eq(rig.ctl.status_line(), "Abandoned the write")
}

///|
test "manual list refresh explains errors including identical errors on later requests" {
  let row = task_fixture()
  let rig = Rig::new([row])
  for
    (code, message) in [
      (500, "Read tasks_list failed"),
      (500, "Read tasks_list failed"),
      (401, "Access revoked"),
      (403, "Access revoked"),
    ] {
    rig.now = rig.now + 2_001UL
    rig.ctl.on_shell_action("refresh_tasks")
    assert_eq(rig.ctl.status_line(), "Refreshing GET /tasks...")
    rig.tick()
    rig.list_wire.reply(@transport.FakeReply::ok({}, status=code))
    rig.tick()
    assert_eq(rig.ctl.status_line(), message)
  }
  assert_false(rig.ctl.feed().active())
}

///|
test "failed save followed by a successful automatic list read" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Untouched by server")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  let reads = rig.list_wire.requests.length()
  rig.bridge_wire.reply(@transport.FakeReply::ok({}, status=403))
  rig.tick()
  assert_eq(rig.list_wire.requests.length(), reads + 1)
  assert_eq(rig.ctl.status_line(), "Access revoked")
  rig.list_wire.reply(@transport.FakeReply::ok({ "items": [task_json(row)] }))
  rig.tick()
  assert_eq(rig.ctl.shell.read_notice.text, "Synced 1 tasks")
  assert_eq(rig.ctl.status_line(), "Access revoked")
  assert_true(rig.port.status(rig.form).dirty)
}

///|
test "failed save and concurrent read in one tick" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.ctl.on_shell_action("refresh_tasks")
  rig.tick()
  rig.port.write_field(rig.form, "/title", "Untouched by server")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  rig.bridge_wire.reply(@transport.FakeReply::ok({}, status=403))
  rig.list_wire.reply(@transport.FakeReply::ok({ "items": [task_json(row)] }))
  rig.tick()
  assert_eq(rig.ctl.shell.read_notice.text, "Synced 1 tasks")
  assert_eq(rig.ctl.status_line(), "Access revoked")
  assert_true(rig.port.status(rig.form).dirty)
}

///|
test "create success concurrent with a list failure" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_shell_action("refresh_tasks")
  rig.tick()
  rig.ctl.on_shell_action("new_task")
  let create = rig.ctl.operation_form(CREATE_OP)
  rig.port.write_field(create, "/title", "Posted")
  rig.ctl.on_shell_action("submit_create")
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::ok(
      task_json({ ..row, id: "tsk_new", title: "Posted", }),
      status=201,
    ),
  )
  rig.list_wire.reply(@transport.FakeReply::ok({}, status=500))
  rig.tick()
  assert_eq(rig.ctl.shell.read_notice.text, "Read tasks_list failed")
  assert_true(rig.ctl.status_line().has_prefix("Created tsk_new (receipt #"))
  assert_eq(rig.ctl.selected(), "tsk_new")
}

///|
test "a later explicit refresh shows failures after a successful save" {
  for
    (code, message) in [
      (500, "Read tasks_list failed"),
      (401, "Access revoked"),
    ] {
    let row = task_fixture()
    let rig = Rig::new([row])
    rig.ctl.on_selected(row.id)
    rig.port.write_field(rig.form, "/title", "Saved title")
    assert_eq(rig.port.submit_form(rig.form), 0)
    rig.tick()
    let saved = { ..row, title: "Saved title", revision: row.revision + 1, }
    rig.bridge_wire.reply(@transport.FakeReply::ok(task_json(saved)))
    rig.tick()
    assert_true(rig.ctl.status_line().has_prefix("Saved (receipt #"))
    rig.list_wire.reply(
      @transport.FakeReply::ok({ "items": [task_json(saved)] }),
    )
    rig.tick()
    assert_false(rig.ctl.feed().active())
    let reads = rig.list_wire.requests.length()
    rig.ctl.on_shell_action("refresh_tasks")
    assert_eq(rig.ctl.status_line(), "Refreshing GET /tasks...")
    rig.tick()
    assert_eq(rig.list_wire.requests.length(), reads + 1)
    rig.list_wire.reply(@transport.FakeReply::ok({}, status=code))
    rig.tick()
    assert_eq(rig.ctl.status_line(), message)
  }
}

///|
test "a list failure is newer than filter feedback" {
  let rig = Rig::new([task_fixture()])
  rig.ctl.on_shell_action("refresh_tasks")
  rig.tick()
  rig.ctl.on_shell_action("filter_blocked")
  assert_eq(rig.ctl.status_line(), "Showing Blocked tasks")
  rig.list_wire.reply(@transport.FakeReply::ok({}, status=500))
  rig.tick()
  assert_eq(rig.ctl.status_line(), "Read tasks_list failed")
}

///|
test "retrying a refused edit replaces the refusal with the new receipt" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Rejected title")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::field_errors(
      [{ pointer: "/title", code: "invalid_field", message: "Invalid title", }],
      code="invalid_field",
    ),
  )
  rig.tick()
  assert_eq(rig.ctl.status_line(), "Server rejected the write at /title")
  rig.port.write_field(rig.form, "/title", "Corrected title")
  assert_eq(rig.ctl.status_line(), "Server rejected the write at /title")
  assert_eq(rig.port.submit_form(rig.form), 0)
  assert_true(rig.ctl.status_line().contains("in flight"))
  rig.tick()
  let saved = { ..row, title: "Corrected title", revision: row.revision + 1, }
  rig.bridge_wire.reply(@transport.FakeReply::ok(task_json(saved)))
  rig.list_wire.reply(@transport.FakeReply::ok({ "items": [task_json(saved)] }))
  rig.tick()
  assert_true(rig.ctl.status_line().has_prefix("Saved (receipt #"))
  assert_false(rig.port.status(rig.form).dirty)
}

///|
test "a refusal stops taking priority when the edit form changes target" {
  let row = task_fixture()
  let other = { ..row, id: "tsk_other", }
  let rig = Rig::new([row, other])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Rejected title")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  rig.bridge_wire.reply(@transport.FakeReply::ok({}, status=403))
  rig.tick()
  assert_eq(rig.ctl.status_line(), "Access revoked")
  rig.ctl.on_selected(other.id)
  assert_true(rig.ctl.status_line().has_prefix("Selected tsk_other"))
}

///|
test "a remotely removed task keeps its draft until it is discarded" {
  let row = task_fixture()
  let other = second_fixture()
  let rig = Rig::new([row, other])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Local unsaved title")
  rig.ctl.on_shell_action("refresh_tasks")
  rig.list_lands([other])
  assert_true(rig.ctl.forms.slots.get(rig.form).unwrap().orphaned)
  rig.ctl.on_selected(other.id)
  assert_eq(rig.ctl.selected(), row.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), "Local unsaved title")
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  assert_true(rig.bridge_wire.requests.is_empty())
  rig.ctl.on_shell_action("discard_draft")
  assert_eq(rig.ctl.selected(), other.id)
  assert_eq(rig.port.read_field(rig.form, "/title"), other.title)
  assert_false(rig.port.status(rig.form).dirty)
  assert_false(rig.ctl.forms.slots.get(rig.form).unwrap().orphaned)
}

///|
test "discard reloads the latest same-task baseline and clears a secret" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Local unsaved title")
  set_audit_note(rig.port, rig.form, rig.ctl.host.driver(), "SYNTHETIC-AUDIT")
  let current = {
    ..row,
    title: "New server title",
    revision: row.revision + 1,
  }
  rig.ctl.on_shell_action("refresh_tasks")
  rig.list_lands([current])
  rig.ctl.on_shell_action("discard_draft")
  assert_eq(rig.port.read_field(rig.form, "/title"), current.title)
  assert_eq(
    rig.port.read_field(rig.form, "/expected_revision"),
    current.revision.to_string(),
  )
  assert_false(rig.port.status(rig.form).secret_has_value)
  assert_false(rig.port.status(rig.form).dirty)
}

///|
test "a key collision does not replay and can still be abandoned" {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Colliding edit")
  assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
  rig.tick()
  rig.bridge_wire.reply(@transport.FakeReply::digest_mismatch())
  rig.tick()
  assert_eq(
    rig.ctl.forms.frozen_write(),
    Some((rig.port.status(rig.form).frozen_intent, KeyCollision)),
  )
  rig.ctl.on_shell_action("replay_frozen")
  rig.tick()
  assert_eq(rig.bridge_wire.requests.length(), 1)
  rig.ctl.on_shell_action("discard_draft")
  assert_eq(rig.port.read_field(rig.form, "/title"), "Colliding edit")
  rig.ctl.on_shell_action("abandon_frozen")
  rig.tick()
  assert_true(rig.ctl.forms.frozen_write() is None)
  assert_eq(rig.port.read_field(rig.form, "/title"), "Colliding edit")
}

///|
test "a failed conflict read can be retried without discarding the local draft" {
  for cancel in [false, true] {
    let row = task_fixture()
    let rig = Rig::new([row])
    rig.ctl.on_selected(row.id)
    rig.port.write_field(rig.form, "/title", "Local edit")
    assert_eq(rig.port.submit_form(rig.form), @runtime_abi.OK)
    rig.tick()
    rig.bridge_wire.reply(
      @transport.FakeReply::revision_conflict(
        revision="2",
        code="task.revision_conflict",
        pointer="/expected_revision",
      ),
    )
    rig.tick()
    assert_true(rig.port.status(rig.form).has_conflict)
    assert_eq(rig.port.resolve_conflict(rig.form, 1), @runtime_abi.OK)
    rig.tick()
    rig.bridge_wire.reply(@transport.FakeReply::ok({}, status=500))
    rig.tick()
    assert_true(rig.ctl.draft_metadata(rig.form).unwrap().conflict_read_failed)
    if !cancel {
      rig.ctl.on_shell_action("retry_conflict")
      rig.tick()
      let current = { ..row, title: "Current server title", revision: 2, }
      rig.bridge_wire.reply(@transport.FakeReply::ok(task_json(current)))
      rig.tick()
      assert_true(rig.ctl.draft_metadata(rig.form).unwrap().conflict_ready)
      assert_true(rig.port.status(rig.form).has_conflict)
      assert_eq(rig.port.read_field(rig.form, "/title"), "Local edit")
      assert_eq(rig.port.resolve_conflict(rig.form, 1), @runtime_abi.OK)
      assert_eq(rig.port.read_field(rig.form, "/title"), current.title)
    } else {
      rig.ctl.on_shell_action("cancel_conflict")
      assert_eq(rig.port.read_field(rig.form, "/title"), "Local edit")
    }
    assert_false(rig.port.status(rig.form).has_conflict)
  }
}

///|
fn dt2_failed_conflict() -> Rig raise {
  let row = task_fixture()
  let rig = Rig::new([row])
  rig.ctl.on_selected(row.id)
  rig.port.write_field(rig.form, "/title", "Local title")
  assert_eq(rig.port.submit_form(rig.form), 0)
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::revision_conflict(
      revision="2",
      code="task.revision_conflict",
      pointer="/expected_revision",
    ),
  )
  rig.tick()
  assert_true(rig.port.status(rig.form).has_conflict)
  assert_eq(rig.port.resolve_conflict(rig.form, 1), 0)
  rig.tick()
  rig.bridge_wire.reply(@transport.FakeReply::ok({}, status=500))
  rig.tick()
  assert_true(rig.port.status(rig.form).has_conflict)
  return rig
}

///|
test "conflict read preserves refusal order and the visible pane owns its message" {
  let rig = dt2_failed_conflict()
  let edit = rig.form
  let old = rig.ctl.forms.submit_result(edit).unwrap()
  let old_seq = rig.ctl.shell.refusals[edit].notice.seq
  rig.ctl.on_shell_action("new_task")
  let create = rig.ctl.operation_form(CREATE_OP)
  rig.port.write_field(create, "/title", "Created task")
  rig.ctl.on_shell_action("submit_create")
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::field_errors(
      [{ pointer: "/title", code: "invalid_field", message: "Invalid title", }],
      code="invalid_field",
    ),
  )
  rig.tick()
  assert_true(rig.ctl.shell.refusals[create].notice.seq > old_seq)
  let title_reason = rig.ctl.status_line()
  assert_eq(title_reason, "Server rejected the write at /title")
  rig.ctl.on_shell_action("back_to_edit")
  assert_eq(rig.ctl.status_line(), "Task changed on the server")
  rig.ctl.on_shell_action("retry_conflict")
  rig.tick()
  rig.port.write_field(edit, "/title", "While waiting for snapshot")
  rig.tick()
  rig.bridge_wire.reply(
    @transport.FakeReply::ok(
      task_json({ ..task_fixture(), title: "Server", revision: 2, }),
    ),
  )
  rig.tick()
  rig.ctl.on_shell_action("new_task")
  rig.tick()
  let after_seq = rig.ctl.shell.refusals[edit].notice.seq
  let now = rig.ctl.status_line()
  assert_eq(rig.ctl.forms.submit_result(edit), Some(old))
  assert_eq(after_seq, old_seq)
  assert_eq(now, title_reason)
}
