///|
/// Strict verification needs a registered app, because `suggested_ops` and
/// `reconcile_ops` are checked against the names the app actually exposes.
/// The handlers are never invoked here.
fn verify_app() -> @wb.App[Unit] {
  let app : @wb.App[Unit] = @wb.App::new()
  let read = @wb.Policy::require_scopes(["tasks:read"])
  let write = @wb.Policy::require_scopes(["tasks:write"])
  app.add(
    @wb.bind(tasks_list_spec(), read, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_get_spec(), read, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_create_spec(), write, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_update_spec(), write, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_delete_spec(), write, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app
}

///|
test "the five task ops pass strict verification on every target" {
  assert_eq(verify_app().verify(strict=true), [])
}

///|
test "every TaskError maps to the documented status and code" {
  let cases : Array[(TaskError, Int32, String)] = [
    (NotFound(id="tsk_missing"), 404, "task.not_found"),
    (
      RevisionConflict(id="tsk_a", expected=1, actual=2),
      409,
      "task.revision_conflict",
    ),
    (ReviewPending(id="tsk_a"), 422, "task.validation"),
    (StorageUnavailable, 503, "task.storage_unavailable"),
  ]
  for entry in cases {
    let (err, status, code) = entry
    let fault = @wb.IntoFault::fault(err)
    assert_eq(fault.http_status(), status)
    assert_eq(fault.code, code)
  }
}

///|
fn[T] check_codec(
  schema : @wb.Schema[T],
  input : Json,
  canonical : Json,
) -> Unit raise {
  guard schema.decode(input) is Ok(value) else {
    fail("schema rejected \{input.stringify()}")
  }
  assert_eq(schema.encode(value), canonical)
  guard schema.decode(schema.encode(value)) is Ok(decoded) else {
    fail("schema rejected its own encoding of \{input.stringify()}")
  }
  assert_eq(schema.encode(decoded), canonical)
}

///|
fn[T] check_rejected(
  schema : @wb.Schema[T],
  input : Json,
  pointer : String,
) -> Unit raise {
  guard schema.decode(input) is Err(errors) else {
    fail("schema accepted \{input.stringify()}")
  }
  assert_true(errors.iter().any(error => error.pointer == pointer))
}

///|
test "task scalars normalize valid values and reject out-of-range input" {
  let id = task_id_schema()
  let max_id = "i".repeat(64)
  check_codec(id, "  tsk  ", "tsk")
  check_codec(id, Json::string(max_id), Json::string(max_id))
  check_rejected(id, "  id  ", "")
  check_rejected(id, Json::string(max_id + "i"), "")

  let title = task_title_schema()
  let max_title = "x".repeat(120)
  check_codec(title, "  abc  ", "abc")
  check_codec(
    title,
    Json::string(" " + max_title + " "),
    Json::string(max_title),
  )
  check_rejected(title, "  ab  ", "")
  check_rejected(title, Json::string(max_title + "x"), "")

  let priority = task_priority_schema()
  check_codec(priority, 1, 1)
  check_codec(priority, 5, 5)
  check_rejected(priority, 0, "")
  check_rejected(priority, 6, "")

  let status = task_status_schema()
  let states : Array[(Json, TaskStatus)] = [
    ("open", Open),
    ("in_progress", InProgress),
    ("blocked", Blocked),
    ("done", Done),
  ]
  for state in states {
    let (wire, expected) = state
    assert_true(status.decode(wire) is Ok(value) && value == expected)
    assert_eq(status.encode(expected), wire)
  }
  check_rejected(status, "closed", "")

  let note = audit_note_schema()
  let max_note = "n".repeat(500)
  check_codec(note, "n", "n")
  check_codec(note, Json::string(max_note), Json::string(max_note))
  check_rejected(note, "", "")
  check_rejected(note, Json::string(max_note + "n"), "")
}

///|
test "read schemas preserve optional filters and the public task shape" {
  let list_input = task_list_input_schema()
  check_codec(list_input, {}, {})
  check_codec(list_input, { "status": "blocked", "q": "  task  " }, {
    "status": "blocked",
    "q": "task",
  })
  check_rejected(list_input, { "q": "  " }, "/q")
  let max_query = Json::string("q".repeat(120))
  check_codec(list_input, { "q": max_query }, { "q": max_query })
  check_rejected(list_input, { "q": Json::string("q".repeat(121)) }, "/q")
  check_codec(task_id_input_schema(), { "id": "  tsk_a  " }, { "id": "tsk_a" })
  check_rejected(task_id_input_schema(), { "id": "id" }, "/id")

  let item : Json = {
    "id": "tsk_a",
    "title": "Read the task",
    "status": "in_progress",
    "priority": 2,
    "needs_review": true,
    "revision": 1,
    "updated_by": "human-alice",
    "updated_at_ms": 1766000000000.0,
  }
  let item_schema = task_item_schema()
  check_codec(item_schema, item, item)
  guard item_schema.decode(item) is Ok(decoded) else {
    fail("invalid task item")
  }
  assert_eq(decoded.updated_at_ms, 1766000000000.0)
  let list_output = task_list_output_schema()
  check_codec(list_output, { "items": [] }, { "items": [] })
  check_codec(list_output, { "items": [item] }, { "items": [item] })
  check_rejected(list_output, { "items": [{}] }, "/items/0/id")

  guard item is Object(fields) else {
    fail("task item fixture must be an object")
  }
  fields["revision"] = 0
  check_rejected(item_schema, item, "/revision")
  fields["revision"] = 1
  fields["updated_at_ms"] = -1
  check_rejected(item_schema, item, "/updated_at_ms")
}

///|
test "create defaults apply only when the fields are omitted" {
  let schema = task_create_input_schema()
  let minimal : Json = { "title": "  New task  " }
  guard schema.decode(minimal) is Ok(input) else {
    fail("minimal create rejected")
  }
  assert_true(input.status is Open)
  assert_eq(input.priority, 3)
  assert_false(input.needs_review)
  check_codec(schema, minimal, {
    "title": "New task",
    "status": "open",
    "priority": 3,
    "needs_review": false,
  })

  let explicit : Json = {
    "title": "New task",
    "status": "blocked",
    "priority": 5,
    "needs_review": true,
    "audit_note": "private",
  }
  check_codec(schema, explicit, explicit)
  check_rejected(schema, { "title": "New task", "priority": 0 }, "/priority")
  check_rejected(
    schema,
    { "title": "New task", "audit_note": "" },
    "/audit_note",
  )
}

///|
test "update and delete enforce the minimum revision on the wire" {
  let update = task_update_input_schema()
  let patch : Json = {
    "id": "tsk_a",
    "title": "Updated task",
    "status": "done",
    "priority": 1,
    "needs_review": false,
    "expected_revision": 1,
    "audit_note": "private",
  }
  check_codec(update, patch, patch)
  check_rejected(
    update,
    {
      "id": "tsk_a",
      "title": "Updated task",
      "status": "done",
      "priority": 1,
      "needs_review": false,
      "expected_revision": 0,
    },
    "/expected_revision",
  )

  let delete = task_delete_input_schema()
  let request : Json = { "id": "tsk_a", "expected_revision": 1 }
  check_codec(delete, request, request)
  check_rejected(
    delete,
    { "id": "tsk_a", "expected_revision": 0 },
    "/expected_revision",
  )

  let output = task_delete_output_schema()
  let receipt : Json = { "deleted_id": "tsk_a", "final_revision": 1 }
  check_codec(output, receipt, receipt)
  check_rejected(
    output,
    { "deleted_id": "tsk_a", "final_revision": 0 },
    "/final_revision",
  )
}

///|
test "audit notes are write-only and absent from output schemas" {
  let create = task_create_input_schema()
  let update = task_update_input_schema()
  assert_true(create.contains_secret())
  assert_true(update.contains_secret())
  // Secret on the scalar itself too, so reusing it at a field that forgets
  // `secret=true` still produces a `writeOnly` property.
  assert_true(audit_note_schema().contains_secret())
  assert_true(
    audit_note_schema().json_schema() is { "writeOnly": Json::True, .. },
  )
  for schema in [create.json_schema(), update.json_schema()] {
    assert_true(
      schema
      is { "properties": { "audit_note": { "writeOnly": true, .. }, .. }, .. },
    )
  }
  let item = task_item_schema()
  let deleted = task_delete_output_schema()
  assert_false(item.contains_secret())
  assert_false(deleted.contains_secret())
  assert_false(task_list_output_schema().contains_secret())
  for schema in [item.json_schema(), deleted.json_schema()] {
    assert_false(schema is { "properties": { "audit_note": _, .. }, .. })
  }
}
