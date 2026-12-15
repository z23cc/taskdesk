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
async test "a live SSE subscriber replays missed changes over real TCP" {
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
    let (created, body) = @ahttp.post(
      "http://127.0.0.1:\{port}/tasks",
      "{\"title\":\"Created for the SSE subscriber\",\"priority\":2,\"needs_review\":false}",
      headers={
        "Authorization": "Bearer human-alice",
        "Idempotency-Key": "sse-create-1",
        "Content-Type": "application/json",
      },
    )
    assert_eq(created.code, 201)
    assert_true(body.text().contains("\"revision\":1"))
    let (resp, stream) = @ahttp.get_stream("http://127.0.0.1:\{port}/events", headers={
      "Authorization": "Bearer human-alice",
      "Last-Event-ID": "0",
    })
    defer stream.close()
    assert_eq(resp.code, 200)
    let frame = @async.with_timeout_opt(3_000, () => stream.read_until("\n\n"))
    guard frame is Some(Some(text)) else { fail("no SSE frame arrived") }
    assert_true(text.contains("event: changed"))
    assert_true(text.contains("\"kind\":\"created\""))
    assert_true(text.contains("\"actor\":\"human-alice\""))
    server.close()
    serving.wait()
  })
}
