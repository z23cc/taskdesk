///|
priv struct ScriptedTransport {
  requests : Array[(Int32, @transport.OpHttpRequest)]
  mut completion : Result[@transport.HttpReply, @transport.TransportError]?
}

///|
fn ScriptedTransport::new() -> ScriptedTransport {
  { requests: [], completion: None, }
}

///|
impl @transport.HttpTransport for ScriptedTransport with fn poll(self, pending) {
  if pending.is_empty() {
    return None
  }
  guard pending is [(ticket, request)] else { panic() }
  if !(self.requests.last() is Some((previous, _)) && previous == ticket) {
    self.requests.push((ticket, request))
  }
  guard self.completion is Some(result) else { return None }
  self.completion = None
  Some((ticket, result))
}

///|
fn ScriptedTransport::reply(
  self : ScriptedTransport,
  reply : @transport.FakeReply,
) -> Unit {
  guard reply is Replied(status~, body~) else { panic() }
  self.completion = Some(Ok(@transport.HttpReply::new(status~, body~)))
}

///|
fn task_fixture() -> TaskRow {
  {
    id: "tsk_first",
    title: "任务 initial",
    status: "open",
    priority: 2,
    needs_review: false,
    revision: 1,
    updated_by: "human-alice",
  }
}

///|
fn task_json(row : TaskRow) -> Json {
  {
    "id": row.id,
    "title": row.title,
    "status": row.status,
    "priority": row.priority,
    "needs_review": row.needs_review,
    "revision": row.revision,
    "updated_by": row.updated_by,
    "updated_at_ms": 1766000123000.0,
  }
}

///|
fn form_fixture(
  choose_task~ : Bool = true,
) -> (TaskForms, Int32, @signal.SceneDriver) raise {
  let bridge = @runtime_bridge.RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="taskdesk-test",
      tenant="local",
      subject="human-alice",
    ),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="test-update-key"),
    ),
  )
  assert_eq(register_taskdesk_ops(bridge), 0)
  let forms = TaskForms::new(bridge, clock=() => 0UL)
  let port : &@runtime_abi.FormPort = forms
  let form = port.open_form(EDIT_OP, "", Json::object({}))
  assert_true(form > 0)
  if choose_task {
    assert_true(forms.retarget(form, task_fixture()))
  }
  (forms, form, @signal.SceneDriver::new(@signal.Graph::new()))
}

///|
test "the command input stays local and is released when its form closes" {
  let (forms, edit, _) = form_fixture()
  let port : &@runtime_abi.FormPort = forms
  let palette = port.open_form(PALETTE_OP, "", Json::object({}))
  assert_true(palette > 0 && palette != edit)
  port.write_field(palette, PALETTE_QUERY, "任务")
  assert_eq(port.read_field(palette, PALETTE_QUERY), "任务")
  assert_eq(port.read_field(edit, "/title"), "任务 initial")
  assert_eq(forms.persistable_snapshot(palette), None)
  assert_eq(port.submit_form(palette), @runtime_abi.ERR_INVALID_ARG)
  let transport = ScriptedTransport::new()
  forms.pump(transport)
  assert_true(transport.requests.is_empty())
  assert_eq(port.close_form(palette), @runtime_abi.OK)
  assert_eq(port.read_field(palette, PALETTE_QUERY), "")
}

///|
fn set_audit_note(
  port : &@runtime_abi.FormPort,
  form : Int32,
  driver : @signal.SceneDriver,
  note : String,
) -> Unit raise {
  let secret = @signal.SecretBuffer::new(driver.root_scope())
  assert_true(secret.insert_text(note))
  port.write_secret(form, "/audit_note", secret)
}

///|
test "FormPort routes typed edits, keeps audit notes private and settles a 200" {
  let (forms, form, driver) = form_fixture()
  let port : &@runtime_abi.FormPort = forms
  let idle = @runtime_abi.FormStatus::idle()
  assert_eq(port.pointer_kind(EDIT_OP, "/title"), Readable)
  assert_eq(port.pointer_kind(EDIT_OP, "/audit_note"), WriteOnly)
  assert_eq(port.pointer_kind(EDIT_OP, "/unknown"), Unknown)
  assert_eq(port.status(form), idle)
  port.write_field(form, "/needs_review", "true")
  assert_eq(port.read_field(form, "/needs_review"), "true")
  assert_true(port.status(form).dirty)
  port.write_field(form, "/needs_review", "false")
  assert_eq(port.read_field(form, "/needs_review"), "false")
  port.write_field(form, "/title", "更新 task title")
  port.write_field(form, "/status", "blocked")
  port.write_field(form, "/priority", "4")
  assert_eq(port.read_field(form, "/title"), "更新 task title")
  assert_eq(port.read_field(form, "/status"), "blocked")
  assert_eq(port.read_field(form, "/priority"), "4")

  let note = "private test audit marker"
  set_audit_note(port, form, driver, note)
  assert_eq(port.status(form), { ..idle, dirty: true, secret_has_value: true, })
  assert_eq(port.read_field(form, "/audit_note"), "")
  let controller = SliceController::new(
    @runtime_abi.RuntimeHost::new(
      driver,
      @runtime_abi.HostConfig::new(
        contract_version=CONTRACT_VERSION,
        contract_sha256=CONTRACT_SHA256,
        platform="test",
        write_only_fields=write_only_fields(),
      ),
      forms~,
    ),
    forms,
    TaskListFeed::new(credentials=@transport.Credentials::none()),
  )
  let state = controller.state_json()
  assert_false(state.contains(note))
  guard @transport.parse_body(state) is Parsed(Object(fields)) &&
    fields.get("form") is Some(Object(status)) else {
    fail("expected the open form in controller state")
  }
  assert_eq(status.get("secret_has_value"), Some(Json::boolean(true)))
  let snapshot = forms.persistable_snapshot(form).unwrap().stringify()
  assert_false(snapshot.contains(note))
  assert_false(snapshot.contains("audit_note"))

  let wire = ScriptedTransport::new()
  assert_eq(port.submit_form(form), 0)
  assert_true(port.status(form).in_flight)
  forms.pump(wire, budget=1)
  assert_true(port.status(form).in_flight)
  let request = wire.requests[0].1
  assert_eq(request.path, "/tasks/tsk_first")
  let expected : Json = {
    "title": "更新 task title",
    "status": "blocked",
    "priority": 4,
    "needs_review": false,
    "expected_revision": 1,
    "audit_note": note,
  }
  assert_eq(request.body, Some(expected))
  let original = task_fixture()
  wire.reply(
    @transport.FakeReply::ok(
      task_json({
        ..original,
        title: "更新 task title",
        status: "blocked",
        priority: 4,
        revision: 2,
      }),
    ),
  )
  forms.pump(wire, budget=1)
  assert_eq(port.status(form), idle)
  assert_eq(port.read_field(form, "/expected_revision"), "2")
}

///|
test "FormPort resolves a revision conflict by keeping the draft or loading server fields" {
  for action in [2, 1] {
    let (forms, form, driver) = form_fixture()
    let port : &@runtime_abi.FormPort = forms
    let wire = ScriptedTransport::new()
    port.write_field(form, "/title", "Local draft")
    set_audit_note(port, form, driver, "kept until resolved")

    assert_eq(port.submit_form(form), 0)
    wire.reply(
      @transport.FakeReply::revision_conflict(
        revision="2",
        code="task.revision_conflict",
        pointer="/expected_revision",
      ),
    )
    forms.pump(wire, budget=1)
    let conflict = port.status(form)
    assert_true(conflict.has_conflict)
    assert_true(conflict.secret_has_value)
    assert_false(conflict.in_flight)

    assert_eq(port.resolve_conflict(form, action), 0)
    let original = task_fixture()
    wire.reply(
      @transport.FakeReply::ok(
        task_json({
          ..original,
          title: "服务器 server title",
          priority: 5,
          needs_review: true,
          revision: 2,
        }),
      ),
    )
    forms.pump(wire, budget=1)
    assert_eq(wire.requests.length(), 2)
    let readback = wire.requests[1].1
    assert_eq(readback.verb, Get)
    assert_eq(readback.path, "/tasks/tsk_first")
    let resolved = port.status(form)
    assert_false(resolved.has_conflict)
    assert_eq(port.read_field(form, "/expected_revision"), "2")
    if action == 2 {
      assert_true(resolved.dirty)
      assert_true(resolved.secret_has_value)
      assert_eq(port.read_field(form, "/title"), "Local draft")
    } else {
      assert_eq(resolved, @runtime_abi.FormStatus::idle())
      assert_eq(port.read_field(form, "/title"), "服务器 server title")
      assert_eq(port.read_field(form, "/priority"), "5")
      assert_eq(port.read_field(form, "/needs_review"), "true")
    }
  }
}

///|
test "FormPort exposes a 422 on needs_review and preserves the draft" {
  let (forms, form, _) = form_fixture()
  let port : &@runtime_abi.FormPort = forms
  let wire = ScriptedTransport::new()
  port.write_field(form, "/needs_review", "true")
  port.write_field(form, "/status", "done")
  assert_eq(port.submit_form(form), 0)
  wire.reply(
    @transport.FakeReply::field_errors(
      [
        {
          pointer: "/needs_review",
          code: "task.validation",
          message: "Clear needs_review before setting done",
        },
      ],
      code="task.validation",
    ),
  )
  forms.pump(wire, budget=1)
  assert_eq(
    forms.slots[form].validation_messages.get("/needs_review"),
    Some("Clear needs_review before setting done"),
  )
  let rejected = port.status(form)
  assert_eq(rejected.field_errors, [("/needs_review", "invalid_field")])
  guard wire.requests[0].1.body is Some(Object(fields)) else {
    fail("expected a JSON task update")
  }
  assert_eq(fields.get("needs_review"), Some(Json::boolean(true)))
  assert_true(rejected.dirty)
  assert_false(rejected.in_flight)
  assert_false(rejected.has_conflict)
  assert_eq(rejected.frozen_intent, -1)
  assert_eq(port.read_field(form, "/needs_review"), "true")
}

///|
test "lost write freezes the original key and blocks retarget until replay settles" {
  let (forms, form, _) = form_fixture()
  let port : &@runtime_abi.FormPort = forms
  let wire = ScriptedTransport::new()
  let original = task_fixture()
  let next = {
    ..original,
    id: "tsk_second",
    title: "另一项任务",
    priority: 5,
    revision: 7,
    needs_review: true,
  }
  port.write_field(form, "/title", "Updated once")
  assert_eq(port.submit_form(form), 0)
  assert_true(port.status(form).in_flight)
  assert_false(forms.retarget(form, next))
  assert_eq(forms.task_of(form), original.id)

  wire.completion = Some(Err(Lost(reason="connection dropped")))
  forms.pump(wire, budget=1)
  let sent = wire.requests[0].1
  let key = sent.header("Idempotency-Key").unwrap()
  let frozen = port.status(form)
  assert_true(frozen.frozen_intent >= 0)
  assert_false(frozen.in_flight)
  assert_true(frozen.frozen_key.has_prefix("****"))
  assert_false(frozen.frozen_key.contains(key))
  assert_false(forms.retarget(form, next))
  assert_eq(forms.task_of(form), original.id)

  assert_eq(port.resolve_frozen(frozen.frozen_intent, 1), 0)
  assert_true(port.status(form).in_flight)
  wire.reply(
    @transport.FakeReply::ok(
      task_json({ ..original, title: "Updated once", revision: 2, }),
    ),
  )
  forms.pump(wire, budget=1)
  assert_eq(wire.requests.length(), 2)
  let replay = wire.requests[1].1
  assert_eq(replay.header("Idempotency-Key"), Some(key))
  assert_eq(replay.path, sent.path)
  assert_eq(replay.body, sent.body)
  assert_eq(port.status(form), @runtime_abi.FormStatus::idle())

  assert_true(forms.retarget(form, next))
  assert_eq(forms.open_slots(EDIT_OP), [form])
  assert_eq(forms.task_of(form), next.id)
  assert_eq(port.read_field(form, "/title"), next.title)
  assert_eq(port.read_field(form, "/priority"), "5")
  assert_eq(port.read_field(form, "/needs_review"), "true")
  assert_eq(port.read_field(form, "/expected_revision"), "7")
}

///|
test "FormPort ignores edits and Save before any task selection" {
  let (forms, empty, driver) = form_fixture(choose_task=false)
  let port : &@runtime_abi.FormPort = forms
  assert_eq(forms.task_of(empty), "")
  let before = port.status(empty)
  let title = port.read_field(empty, "/title")
  let review = port.read_field(empty, "/needs_review")
  port.write_field(empty, "/title", "unbound edit")
  port.write_field(empty, "/needs_review", "true")
  set_audit_note(port, empty, driver, "unbound secret")
  assert_eq(port.status(empty), before)
  assert_false(port.status(empty).dirty)
  assert_false(port.status(empty).secret_has_value)
  assert_false(port.status(empty).has_conflict)
  assert_eq(port.read_field(empty, "/title"), title)
  assert_eq(port.read_field(empty, "/needs_review"), review)
  assert_eq(port.submit_form(empty), @runtime_abi.OK)
  let wire = ScriptedTransport::new()
  forms.pump(wire, budget=1)
  assert_true(wire.requests.is_empty())
}

///|
test "FormPort refuses to replay a key collision" {
  let (forms, form, _) = form_fixture()
  let port : &@runtime_abi.FormPort = forms
  let wire = ScriptedTransport::new()
  port.write_field(form, "/title", "Colliding edit")
  assert_eq(port.submit_form(form), @runtime_abi.OK)
  forms.pump(wire, budget=1)
  wire.reply(@transport.FakeReply::digest_mismatch())
  forms.pump(wire, budget=1)
  let intent = port.status(form).frozen_intent
  assert_true(intent >= 0)
  assert_eq(port.resolve_frozen(intent, 1), @runtime_abi.ERR_WRITE_GATE_CLOSED)
  forms.pump(wire, budget=1)
  assert_eq(wire.requests.length(), 1)
  assert_eq(port.status(form).frozen_intent, intent)
  assert_eq(port.resolve_frozen(intent, 4), @runtime_abi.OK)
}
