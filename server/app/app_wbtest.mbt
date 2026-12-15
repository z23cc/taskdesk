///|
fn temp_db(label : String) -> String {
  "/tmp/taskdesk-\{label}-\{@async.now()}.db"
}

///|
fn open_store(label : String) -> @db.TaskSqliteStore raise @api.TaskError {
  @db.TaskSqliteStore::open(
    temp_db(label),
    now_ms=@async.now,
    hub=@hub.EventHub::new(),
  )
}

///|
fn write_deps(store : @db.TaskSqliteStore) -> @wb.RuntimeDeps {
  @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
}

///|
async test "the full HTTP surface passes strict router verification" {
  let store = open_store("router-verify")
  let app = taskdesk_app()
  assert_eq(app.verify(strict=true), [])
  let deps = write_deps(store)
  let mcp = build_mcp(app, deps~)
  let router = build_router(app, deps~, mcp_mount=mcp.http_mount())
  assert_eq(router.verify(strict=true), [])
  assert_eq(mcp.verify(), [])
}

///|
async test "the SQLite store passes idempotency store conformance" {
  let store = open_store("conformance")
  // `releases_on_local_rollback=true`: every mutation lives inside the single
  // uncommitted transaction that `abandon` physically rolls back.
  assert_eq(
    @tk.check_idempotency_store_conformance(
      store as &@wb.IdempotencyStore,
      releases_on_local_rollback=true,
    ),
    None,
  )
}

///|
async test "a committed write appends exactly one change_log row and a rejected write appends none" {
  let store = open_store("atomicity")
  let app = taskdesk_app()
  let deps = write_deps(store)
  let principal = @wb.Principal::from_bearer(human_identity())
  let reader = store.open_changes()
  defer reader.close()
  assert_eq(reader.max_seq(), 0L)
  let created = app.call(
    @api.tasks_create_spec(),
    store,
    {
      title: "Atomic create",
      status: Open,
      priority: 3,
      needs_review: false,
      audit_note: Some("never persisted"),
    },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="atomic-create-1"),
  )
  guard created is Ok(task) else { fail("create failed") }
  assert_eq(task.revision, 1)
  let rows = reader.read_since(0L, limit=64)
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].kind, "created")
  assert_eq(rows[0].task_id, task.id)
  assert_eq(rows[0].actor, "human-alice")

  // A rejected write must leave no trace: no change_log row, no receipt.
  let rejected = app.call(
    @api.tasks_update_spec(),
    store,
    {
      id: task.id,
      expected_revision: 99,
      title: "Stale write",
      status: Blocked,
      priority: 1,
      needs_review: false,
      audit_note: None,
    },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="atomic-stale-1"),
  )
  assert_true(rejected is Err(f) && f.code == "task.revision_conflict")
  assert_eq(reader.max_seq(), 1L)

  // Aborting released the key, so the same key can carry a corrected write.
  let fixed = app.call(
    @api.tasks_update_spec(),
    store,
    {
      id: task.id,
      expected_revision: 1,
      title: "Corrected write",
      status: Blocked,
      priority: 1,
      needs_review: false,
      audit_note: None,
    },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="atomic-stale-1"),
  )
  assert_true(fixed is Ok(v) && v.revision == 2)
  assert_eq(reader.max_seq(), 2L)
}

///|
async test "concurrent in-process writes both commit" {
  let store = open_store("concurrent")
  let app = taskdesk_app()
  let deps = write_deps(store)
  let principal = @wb.Principal::from_bearer(human_identity())
  let results = @async.all([
    () => {
      app.call(
        @api.tasks_create_spec(),
        store,
        {
          title: "Concurrent task A",
          status: Open,
          priority: 1,
          needs_review: false,
          audit_note: None,
        },
        principal~,
        deps~,
        req=@wb.RequestMeta::new(replay_key="concurrent-a"),
      )
    },
    () => {
      app.call(
        @api.tasks_create_spec(),
        store,
        {
          title: "Concurrent task B",
          status: Open,
          priority: 2,
          needs_review: false,
          audit_note: None,
        },
        principal~,
        deps~,
        req=@wb.RequestMeta::new(replay_key="concurrent-b"),
      )
    },
  ])
  for result in results {
    assert_true(result is Ok(_))
  }
  // Three seeded tasks plus both concurrent creates.
  assert_eq(store.list_tasks({ status: None, q: None, }).items.length(), 5)
}

///|
async test "ping is public and a reader can replay SSE changes over real TCP" {
  let store = open_store("sse")
  let app = taskdesk_app()
  let deps = write_deps(store)
  let mcp = build_mcp(app, deps~)
  let router = build_router(app, deps~, mcp_mount=mcp.http_mount())
  let server = @rt.NativeHttpServer::bind(
    router,
    store,
    addr="127.0.0.1:0",
    config=@rt.HttpServerConfig::new(shutdown_grace_ms=500),
  )
  let port = server.port()
  @async.with_task_group(group => {
    let serving = group.spawn(() => server.serve())
    let base = "http://127.0.0.1:\{port}"
    let (ping, _) = @ahttp.get(base + "/ping")
    assert_eq(ping.code, 200)
    let (anonymous, _) = @ahttp.get(base + "/events")
    assert_eq(anonymous.code, 401)
    let (created, body) = @ahttp.post(
      base + "/tasks",
      "{\"title\":\"Created for the SSE subscriber\",\"priority\":2,\"needs_review\":false}",
      headers={
        "Authorization": "Bearer human-alice",
        "Idempotency-Key": "sse-create-1",
        "Content-Type": "application/json",
      },
    )
    assert_eq(created.code, 201)
    assert_true(body.text().contains("\"revision\":1"))
    let (resp, stream) = @ahttp.get_stream(base + "/events", headers={
      "Authorization": "Bearer reader",
      "Last-Event-ID": "0",
    })
    defer stream.close()
    assert_eq(resp.code, 200)
    let frame = @async.with_timeout_opt(3_000, () => stream.read_until("\n\n"))
    guard frame is Some(Some(text)) else { fail("no SSE frame arrived") }
    assert_true(text.contains("event: changed"))
    assert_true(text.contains("\"kind\":\"created\""))
    assert_true(text.contains("\"actor\":\"human-alice\""))

    // An unusable cursor is a gap the client must close with a full reload.
    let (bogus, bogus_stream) = @ahttp.get_stream(base + "/events", headers={
      "Authorization": "Bearer reader",
      "Last-Event-ID": "not-a-sequence",
    })
    defer bogus_stream.close()
    assert_eq(bogus.code, 200)
    let bogus_frame = @async.with_timeout_opt(3_000, () => {
      bogus_stream.read_until("\n\n")
    })
    guard bogus_frame is Some(Some(bogus_text)) else {
      fail("no SSE frame arrived for an invalid cursor")
    }
    assert_true(bogus_text.contains("event: resync"))
    assert_true(bogus_text.contains("\"reason\":\"cursor_invalid\""))

    // An *empty* cursor is not a gap: a client that has never connected starts at
    // the current watermark and must not be told to resync.
    let (empty, empty_stream) = @ahttp.get_stream(base + "/events", headers={
      "Authorization": "Bearer reader",
      "Last-Event-ID": "",
    })
    defer empty_stream.close()
    assert_eq(empty.code, 200)
    assert_true(
      @async.with_timeout_opt(1_000, () => empty_stream.read_until("\n\n"))
      is None,
    )
    server.close()
    serving.wait()
  })
}

///|
async test "tasks_list combines status and literal case-insensitive text filters" {
  let store = open_store("list-filters")
  let harness = @tk.TestHarness::new(
    taskdesk_app(),
    authenticator=BearerAuth::new() as &@wb.Authenticator,
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let created = harness.http_call(
    @api.tasks_create_spec(),
    store,
    {
      title: "External agent at 100%",
      status: InProgress,
      priority: 1,
      needs_review: false,
      audit_note: None,
    },
    headers=[("authorization", "Bearer human-alice")],
    replay_key="filter-fixture",
  )
  guard created is Ok(201, task) else { fail("filter fixture creation failed") }
  let cases : Array[(@api.TaskListInput, Array[String])] = [
    ({ status: Some(Open), q: None, }, ["tsk_seed_welcome", "tsk_seed_agent"]),
    ({ status: None, q: Some("EXTERNAL AGENT"), }, [task.id, "tsk_seed_agent"]),
    ({ status: Some(Open), q: Some("external agent"), }, ["tsk_seed_agent"]),
    ({ status: None, q: Some("%"), }, [task.id]),
  ]
  for entry in cases {
    let (filter, expected) = entry
    let result = harness.http_call(@api.tasks_list_spec(), store, filter, headers=[
      ("authorization", "Bearer reader"),
    ])
    guard result is Ok(200, page) else { fail("filtered list failed") }
    assert_eq(page.items.map(item => item.id), expected)
  }
}

///|
async test "HTTP rejects invalid review state and stale update and delete revisions" {
  let store = open_store("write-faults")
  let harness = @tk.TestHarness::new(
    taskdesk_app(),
    authenticator=BearerAuth::new() as &@wb.Authenticator,
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let headers : Array[(String, String)] = [
    ("authorization", "Bearer human-alice"),
  ]
  let patch : @api.TaskUpdateInput = {
    id: "tsk_seed_sse",
    expected_revision: 1,
    title: "Reviewed",
    status: Done,
    priority: 1,
    needs_review: true,
    audit_note: None,
  }
  let invalid_create = harness.http_call(
    @api.tasks_create_spec(),
    store,
    {
      title: patch.title,
      status: Done,
      priority: 1,
      needs_review: true,
      audit_note: None,
    },
    headers~,
    replay_key="create-pending-review",
  )
  let invalid_update = harness.http_call(
    @api.tasks_update_spec(),
    store,
    patch,
    headers~,
    replay_key="update-pending-review",
  )
  for validation in [invalid_create, invalid_update] {
    guard validation is HttpFault(422, fault, _) else {
      fail("pending review must return HTTP 422")
    }
    assert_eq(fault.code, "task.validation")
    assert_true(
      fault.field_errors.iter().any(error => error.pointer == "/needs_review"),
    )
  }

  let accepted = harness.http_call(
    @api.tasks_update_spec(),
    store,
    { ..patch, needs_review: false, },
    headers~,
    replay_key="review-complete",
  )
  assert_true(accepted is Ok(200, value) && value.revision == 2)

  let stale_update = harness.http_call(
    @api.tasks_update_spec(),
    store,
    { ..patch, needs_review: false, },
    headers~,
    replay_key="stale-update",
  )
  assert_true(
    stale_update is HttpFault(409, f, _) && f.code == "task.revision_conflict",
  )
  let stale_delete = harness.http_call(
    @api.tasks_delete_spec(),
    store,
    { id: patch.id, expected_revision: 1, },
    headers~,
    replay_key="stale-delete",
  )
  assert_true(
    stale_delete is HttpFault(409, f, _) && f.code == "task.revision_conflict",
  )
  assert_eq(store.get_task(patch.id).revision, 2)
}

///|
async test "same-key writes by two subjects have distinct tasks and secret-free receipts" {
  let store = open_store("private-receipts")
  let app = taskdesk_app()
  let deps = write_deps(store)
  let secret = "private audit marker 5f1fa1"
  let input : @api.TaskCreateInput = {
    title: "Task with private audit note",
    status: Open,
    priority: 3,
    needs_review: false,
    audit_note: Some(secret),
  }
  let input_schema = @api.task_create_input_schema()
  let output_schema = @api.task_item_schema()
  let digest = @core.canonical_json_sha256(input_schema.encode(input))
  let replay_key = "shared-create-key"
  let store_interface = store as &@wb.IdempotencyStore
  let ids : Array[String] = []
  for identity in [human_identity(), agent_identity()] {
    let created = app.call(
      @api.tasks_create_spec(),
      store,
      input,
      principal=@wb.Principal::from_bearer(identity),
      deps~,
      req=@wb.RequestMeta::new(replay_key~),
    )
    guard created is Ok(task) else { fail("subject's create failed") }
    assert_eq(task.updated_by, identity.subject)
    ids.push(task.id)
    let scope = @wb.ReplayScope::new(
      tenant=TENANT,
      subject=identity.subject,
      op_name="tasks_create",
      key=replay_key,
    )
    guard store_interface.begin(scope, digest, 0) is Replay(receipt) &&
      receipt.outcome is Succeeded(payload) else {
      fail("subject's stored receipt is missing")
    }
    assert_false(payload.stringify().contains(secret))
    assert_false(payload is { "audit_note": _, .. })
    assert_eq(payload, output_schema.encode(task))
  }
  assert_true(ids[0] != ids[1])

  let listed = store.list_tasks({ status: None, q: Some("private audit note"), })
  assert_eq(listed.items.length(), 2)
  for id in ids {
    assert_true(listed.items.iter().any(item => item.id == id))
  }
  let listing = @api.task_list_output_schema().encode(listed)
  assert_false(listing.stringify().contains(secret))
  let changes = store.open_changes()
  defer changes.close()
  let rows = changes.read_since(0L, limit=10)
  assert_eq(rows.map(row => row.task_id), ids)
  assert_eq(rows.map(row => row.actor), ["human-alice", "agent-bot"])
  for row in rows {
    assert_false(row.to_json().stringify().contains(secret))
  }
}

///|
async test "opening the same SQLite file twice seeds exactly three tasks once" {
  let path = temp_db("seed-once")
  let first = @db.TaskSqliteStore::open(
    path,
    now_ms=() => 1000L,
    hub=@hub.EventHub::new(),
  )
  let filter : @api.TaskListInput = { status: None, q: None, }
  let initial = first.list_tasks(filter)
  assert_eq(initial.items.map(item => item.id), [
    "tsk_seed_sse", "tsk_seed_welcome", "tsk_seed_agent",
  ])
  let second = @db.TaskSqliteStore::open(
    path,
    now_ms=() => 2000L,
    hub=@hub.EventHub::new(),
  )
  let schema = @api.task_list_output_schema()
  assert_eq(schema.encode(second.list_tasks(filter)), schema.encode(initial))
  let changes = second.open_changes()
  defer changes.close()
  assert_eq(changes.max_seq(), 0L)
}

///|
async test "HTTP, MCP HTTP and MCP STDIO replay the same SQLite receipt" {
  let store = open_store("transport-parity")
  let harness = @tk.TestHarness::new(
    taskdesk_app(),
    authenticator=BearerAuth::new() as &@wb.Authenticator,
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let changes = store.open_changes()
  defer changes.close()
  let outcome = @tk.check_three_transport_replay_parity(
    harness,
    @api.tasks_create_spec(),
    store,
    {
      title: "Replay across three transports",
      status: Open,
      priority: 3,
      needs_review: false,
      audit_note: Some("write-only across transports"),
    },
    http_headers=[("authorization", "Bearer human-alice")],
    // Replay is scoped to a subject. The HTTP bearer must name the STDIO subject.
    stdio_identity=human_identity(),
    replay_key="three-transport-replay",
    get_mutations=_ => changes.max_seq().to_int() catch { _ => -1 },
  )
  assert_true(
    outcome is Ok(task) &&
    task.revision == 1 &&
    task.updated_by == "human-alice",
  )
  assert_eq(changes.max_seq(), 1L)
}
