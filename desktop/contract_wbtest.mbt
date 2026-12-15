///|
fn sample_item_json(
  id~ : String = "tsk_a",
  title~ : String = "Draft the plan",
  status~ : String = "open",
  priority~ : Int32 = 2,
  needs_review~ : Bool = true,
  revision~ : Int32 = 1,
  updated_by~ : String = "human-alice",
) -> @json.Json {
  @json.Json::object({
    "id": @json.Json::string(id),
    "title": @json.Json::string(title),
    "status": @json.Json::string(status),
    "priority": @json.Json::number(priority.to_double()),
    "needs_review": if needs_review {
      @json.Json::boolean(true)
    } else {
      @json.Json::boolean(false)
    },
    "revision": @json.Json::number(revision.to_double()),
    "updated_by": @json.Json::string(updated_by),
    "updated_at_ms": @json.Json::number(1766000000000.0),
  })
}

///|
/// The reference projection: `op_binding`'s own payload reader, restricted to
/// the pointers a human edits. `summary_fields` has to agree with it exactly,
/// because the two feed the same controls from different directions -- one from
/// a response payload, one from an already-parsed list row.
fn reference_fields(json : @json.Json) -> Map[String, @ob.FieldDraft] {
  let projected = @ob.project_draft_fields(json)
  let out : Map[String, @ob.FieldDraft] = Map([])
  for pointer in editable_pointers() {
    if projected.get(pointer) is Some(value) {
      out[pointer] = value
    }
  }
  out
}

///|
test "the reference projection keeps only the four editable pointers" {
  let fields = reference_fields(sample_item_json())
  assert_eq(fields.length(), 4)
  for pointer in editable_pointers() {
    assert_true(fields.get(pointer) is Some(_))
  }
  assert_true(fields.get("/title") is Some(RawText("Draft the plan")))
  assert_true(fields.get("/status") is Some(RawText("open")))
  // A JSON number must reach an Integer control without a `.0` tail.
  assert_true(fields.get("/priority") is Some(RawText("2")))
  assert_true(fields.get("/needs_review") is Some(Bool(true)))
}

///|
test "editable_fields never carries revision, id or an audit note" {
  let fields = reference_fields(sample_item_json())
  assert_true(fields.get("/id") is None)
  assert_true(fields.get("/revision") is None)
  assert_true(fields.get("/updated_by") is None)
  assert_true(fields.get(AUDIT_POINTER) is None)
}

///|
test "summary_fields spells every field exactly as the payload path does" {
  for status in ["open", "in_progress", "blocked", "done"] {
    for priority in [1, 3, 5] {
      for needs_review in [true, false] {
        let json = sample_item_json(status~, priority~, needs_review~)
        guard parse_task_item(json) is Some(task) else { fail("unparsed task") }
        let from_json = reference_fields(json)
        let from_summary = summary_fields(task)
        assert_eq(from_summary.length(), from_json.length())
        for pointer in editable_pointers() {
          assert_true(from_summary.get(pointer) == from_json.get(pointer))
        }
      }
    }
  }
}

///|
test "parse_task_list orders by priority then id" {
  let payload = @json.Json::object({
    "items": @json.Json::array([
      sample_item_json(id="tsk_c", priority=1),
      sample_item_json(id="tsk_a", priority=3),
      sample_item_json(id="tsk_b", priority=1),
    ]),
  })
  assert_eq(parse_task_list(payload).map(t => t.id), ["tsk_b", "tsk_c", "tsk_a"])
}

///|
test "filter_tasks matches id and title case-insensitively and by status" {
  let tasks = parse_task_list(
    @json.Json::object({
      "items": @json.Json::array([
        sample_item_json(id="tsk_one", title="Ship the release", status="open"),
        sample_item_json(
          id="tsk_two",
          title="审阅中文标题",
          status="done",
        ),
      ]),
    }),
  )
  assert_eq(filter_tasks(tasks, "", "all").length(), 2)
  assert_eq(filter_tasks(tasks, "SHIP", "all").map(t => t.id), ["tsk_one"])
  assert_eq(filter_tasks(tasks, "中文", "all").map(t => t.id), ["tsk_two"])
  assert_eq(filter_tasks(tasks, "TSK_TWO", "all").map(t => t.id), ["tsk_two"])
  assert_eq(filter_tasks(tasks, "", "done").map(t => t.id), ["tsk_two"])
  assert_eq(filter_tasks(tasks, "ship", "done").length(), 0)
}

///|
test "the update contract treats the server's own 409 code as a conflict" {
  let contract = task_update_contract()
  assert_true(contract.is_conflict_code("task.revision_conflict"))
  // The bare default would silently never match the server.
  assert_false(contract.is_conflict_code("revision_conflict"))
  // A key bound to other arguments is also a 409 but must stay on its own path.
  assert_false(contract.is_conflict_code("idempotency.digest_mismatch"))
}

///|
test "the update contract marks audit_note write-only and the rest required" {
  let contract = task_update_contract()
  assert_true(contract.is_write_only(AUDIT_POINTER))
  for pointer in editable_pointers() {
    assert_true(contract.is_required(pointer))
    assert_false(contract.is_write_only(pointer))
  }
  assert_true(contract.is_required("/expected_revision"))
}

///|
test "stdio_mcp_command spells the exact line an external agent pastes" {
  assert_eq(
    stdio_mcp_command("/opt/taskdesk/server.exe", "/var/db/taskdesk.db"),
    "'/opt/taskdesk/server.exe' --stdio --db '/var/db/taskdesk.db' --subject agent-stdio",
  )
}

///|
test "stdio_mcp_command quotes paths a shell would otherwise split or execute" {
  // A space is the common case and silently produces a *different*, shorter
  // `--db` argument; the rest are the reason quoting is unconditional rather
  // than applied to paths that look suspicious.
  assert_eq(
    stdio_mcp_command("/Applications/My Server.exe", "/Users/a b/My Tasks.db"),
    "'/Applications/My Server.exe' --stdio --db '/Users/a b/My Tasks.db' --subject agent-stdio",
  )
  // The one character single quotes cannot hold: close, escape, reopen.
  assert_eq(
    posix_quote("/Users/o'brien/tasks.db"),
    "'/Users/o'\\''brien/tasks.db'",
  )
  // Command substitution, a statement separator and a variable all survive as
  // literal text rather than being run or expanded.
  for
    hostile in [
      "/tmp/$(id).db", "/tmp/a;rm -rf ~.db", "/tmp/`whoami`.db", "/tmp/${HOME}.db",
      "/tmp/a&b.db", "/tmp/a|b.db", "/tmp/a\nb.db",
    ] {
    let quoted = posix_quote(hostile)
    assert_true(quoted.length() == hostile.length() + 2)
    assert_eq(quoted, "'" + hostile + "'")
  }
}

///|
test "normalize_base_url strips every trailing slash and leaves the rest alone" {
  // `//events` and `//tasks` are 404s, and a 404 is not an auth refusal, so the
  // stream would have reconnected on the ladder forever.
  for
    raw in [
      "http://127.0.0.1:8787/", "http://127.0.0.1:8787//", "http://127.0.0.1:8787///",
    ] {
    assert_eq(normalize_base_url(raw), "http://127.0.0.1:8787")
  }
  assert_eq(
    normalize_base_url("http://127.0.0.1:8787"),
    "http://127.0.0.1:8787",
  )
  // A path prefix keeps its interior slashes; only the tail is trimmed.
  assert_eq(normalize_base_url("http://host:1/api/v1/"), "http://host:1/api/v1")
  assert_eq(normalize_base_url(""), "")
  assert_eq(normalize_base_url("/"), "")
}

///|
/// Drive one submission against `FakeTransport` and report what the session
/// decided, so routing and settlement rules are proven without a server.
fn settle_once(
  contract : @ob.OpContract,
  seed : Map[String, @ob.FieldDraft],
  reply : @ob.FakeReply,
  base_revision~ : String = "1",
) -> (@ob.OpHttpRequest?, @ob.SettleDecision?) {
  let session = @ob.BindingSession::new(
    identity=@ob.IntentScope::new(
      service_origin="http://127.0.0.1:8787",
      tenant="local",
      subject="human-alice",
    ),
    keys=@ob.KeyMint::new(@ob.SequenceKeySource::new(prefix="probe")),
  )
  let driver = @ob.BindingDriver::new(
    session~,
    credentials=@ob.Credentials::bearer("human-alice"),
  )
  register_routes(driver)
  let form_id = driver.open_form(contract~, base_revision~, values=seed)
  let transport = @ob.FakeTransport::new()
  transport.otherwise(reply)
  let (outcome, _) = driver.submit(form_id, now_ms=1000UL)
  guard outcome is Submitted(_) else { return (None, None) }
  let mut decision : @ob.SettleDecision? = None
  // A write settles on the very first pump, so the first round is collected too.
  for round in 0..<5 {
    for
      event in driver.pump(transport, now_ms=1000UL + round.to_uint64() * 500UL) {
      if event is Settled(decision=d, ..) {
        decision = Some(d)
      }
    }
  }
  let started = transport.started()
  let request = if started.is_empty() {
    None
  } else {
    transport.request(started[0])
  }
  (request, decision)
}

///|
fn update_seed() -> Map[String, @ob.FieldDraft] {
  {
    "/id": RawText("tsk_a"),
    "/expected_revision": RawText("1"),
    "/title": RawText("Ship the release"),
    "/status": RawText("open"),
    "/priority": RawText("2"),
    "/needs_review": Bool(false),
  }
}

///|
test "tasks_update projects PATCH /tasks/{id} with an idempotency key" {
  let (request, decision) = settle_once(
    task_update_contract(),
    update_seed(),
    @ob.FakeReply::ok(sample_item_json(revision=2)),
  )
  guard request is Some(req) else { fail("tasks_update was not routed") }
  assert_eq(req.path, "/tasks/tsk_a")
  assert_true(req.verb is Patch)
  assert_true(req.header("Idempotency-Key") is Some(_))
  assert_true(decision is Some(Committed(..)))
}

///|
test "tasks_delete projects DELETE /tasks/{id}?expected_revision=N" {
  let (request, decision) = settle_once(
    task_delete_contract(),
    { "/id": RawText("tsk_a"), "/expected_revision": RawText("3") },
    @ob.FakeReply::ok(
      @json.Json::object({
        "deleted_id": @json.Json::string("tsk_a"),
        "final_revision": @json.Json::number(3.0),
      }),
    ),
    base_revision="3",
  )
  guard request is Some(req) else { fail("tasks_delete was not routed") }
  assert_true(req.verb is Delete)
  assert_eq(req.path, "/tasks/tsk_a?expected_revision=3")
  assert_true(decision is Some(Committed(..)))
}

///|
test "a real 409 revision_conflict settles as RevisionConflict" {
  let (_, decision) = settle_once(
    task_update_contract(),
    update_seed(),
    @ob.FakeReply::revision_conflict(
      revision="2",
      code="task.revision_conflict",
      pointer="/expected_revision",
    ),
  )
  assert_true(decision is Some(RevisionConflict(..)))
}

///|
test "a cross-field 422 settles as FieldErrors pointing at /needs_review" {
  let (_, decision) = settle_once(
    task_update_contract(),
    update_seed(),
    @ob.FakeReply::field_errors(
      [
        {
          pointer: "/needs_review",
          code: "task.validation",
          message: "Task still needs review and cannot be marked done.",
        },
      ],
      code="task.validation",
    ),
  )
  guard decision is Some(FieldErrors(errors)) else {
    fail("expected FieldErrors from a cross-field 422")
  }
  let shown = @ob.FieldErrors::of_field_errors(
    errors,
    known=editable_pointers(),
  )
  assert_true(shown.is_invalid("/needs_review"))
  assert_true(shown.for_pointer("/needs_review") is Some(_))
}

///|
test "a lost response freezes the intent instead of silently retrying" {
  let (_, decision) = settle_once(
    task_update_contract(),
    update_seed(),
    @ob.FakeReply::Dropped(reason="connection cut after commit"),
  )
  // Step 6 of the acceptance run depends on this: an automatic RetrySameKey
  // would replay before the server is killed, and the restart path -- the whole
  // point of a persisted receipt -- would never run.
  guard decision is Some(FrozenForReconcile(reconcile_ops~, ..)) else {
    fail("a lost response did not freeze the intent")
  }
  assert_eq(reconcile_ops, ["tasks_get", "tasks_list"])
}
