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
