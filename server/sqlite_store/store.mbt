///|
priv struct PendingTx {
  db : SqliteDb
  lease : @wb.ReplayLease
  digest : String
}

///|
/// Single-file SQLite store that commits a task mutation, its `change_log`
/// entry and the Webbit idempotency receipt inside one `BEGIN IMMEDIATE`
/// transaction, so a rolled back write can never leave a ghost change entry or
/// an orphan receipt behind.
///
/// Binds every key with its exact byte length (NUL-safe) and never touches
/// `PRAGMA user_version`.
pub struct TaskSqliteStore {
  priv path : String
  priv now_ms : () -> Int64
  priv hub : @hub.EventHub
  priv mut pending : PendingTx?
}

///|
/// Tables plus the `meta` marker that makes first-run seeding happen exactly
/// once, even after every seeded task has been deleted.
const SCHEMA_DDL : String =
  #|CREATE TABLE IF NOT EXISTS meta(
  #|  meta_key TEXT PRIMARY KEY,
  #|  meta_value TEXT NOT NULL
  #|);
  #|CREATE TABLE IF NOT EXISTS tasks(
  #|  id           TEXT PRIMARY KEY,
  #|  title        TEXT NOT NULL,
  #|  status       TEXT NOT NULL CHECK(status IN ('open','in_progress','blocked','done')),
  #|  priority     INTEGER NOT NULL CHECK(priority BETWEEN 1 AND 5),
  #|  needs_review INTEGER NOT NULL CHECK(needs_review IN (0, 1)),
  #|  revision     INTEGER NOT NULL CHECK(revision >= 1),
  #|  updated_by   TEXT NOT NULL CHECK(length(updated_by) BETWEEN 1 AND 64),
  #|  updated_at   INTEGER NOT NULL
  #|);
  #|CREATE TABLE IF NOT EXISTS idempotency_receipts(
  #|  tenant       TEXT NOT NULL,
  #|  subject      TEXT NOT NULL,
  #|  op_name      TEXT NOT NULL,
  #|  idem_key     BLOB NOT NULL,
  #|  digest       TEXT NOT NULL,
  #|  status       TEXT NOT NULL CHECK(status IN ('ok','violation')),
  #|  payload_json TEXT NOT NULL,
  #|  created_at   INTEGER NOT NULL,
  #|  PRIMARY KEY (tenant, subject, op_name, idem_key)
  #|);
  #|CREATE TABLE IF NOT EXISTS change_log(
  #|  seq          INTEGER PRIMARY KEY AUTOINCREMENT,
  #|  kind         TEXT NOT NULL CHECK(kind IN ('created','updated','deleted')),
  #|  task_id      TEXT NOT NULL,
  #|  revision     INTEGER NOT NULL,
  #|  actor        TEXT NOT NULL CHECK(length(actor) BETWEEN 1 AND 64),
  #|  created_at   INTEGER NOT NULL
  #|);

///|
/// Seeded once into an empty database so a fresh checkout has something real to
/// look at. Tuple layout: id, title, status, priority, needs_review.
fn seed_tasks() -> Array[(String, String, String, Int32, Int32)] {
  [
    (
      "tsk_seed_welcome", "欢迎使用 TaskDesk：在右侧编辑区试试全部控件",
      "open", 2, 0,
    ),
    (
      "tsk_seed_agent", "Connect an external agent over STDIO MCP and let it write",
      "open", 3, 0,
    ),
    (
      "tsk_seed_sse", "验证跨进程 SSE 实时推送（change_log 水位追平）",
      "in_progress", 1, 1,
    ),
  ]
}

///|
pub fn TaskSqliteStore::open(
  path : String,
  now_ms~ : () -> Int64,
  hub~ : @hub.EventHub,
) -> TaskSqliteStore raise @api.TaskError {
  let db = open_db(path)
  defer td_sqlite_close(db)
  exec_sql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
  exec_sql(db, "BEGIN IMMEDIATE")
  exec_sql(db, SCHEMA_DDL)
  let marker = prepare_stmt(
    db,
    "INSERT OR IGNORE INTO meta(meta_key, meta_value) VALUES('tasks_seeded', '1')",
    [],
  )
  let first_init = {
    defer td_sqlite_finalize(marker)
    guard td_sqlite_step(marker) == SQLITE_DONE else {
      raise @api.TaskError::StorageUnavailable
    }
    td_sqlite_changes(db) == 1
  }
  if first_init {
    let now = now_ms()
    for seed in seed_tasks() {
      let (id, title, status, priority, needs_review) = seed
      run_stmt_done(
        db,
        "INSERT INTO tasks(id, title, status, priority, needs_review, revision, updated_by, updated_at) VALUES(?, ?, ?, ?, ?, 1, 'system', ?)",
        [
          Text(id),
          Text(title),
          Text(status),
          Int(priority),
          Int(needs_review),
          Int64(now),
        ],
        expect_changes=1,
      )
    }
  }
  exec_sql(db, "COMMIT")
  { path, now_ms, hub, pending: None, }
}

///|
pub fn TaskSqliteStore::hub(self : TaskSqliteStore) -> @hub.EventHub {
  self.hub
}

///|
fn scope_params(scope : @wb.ReplayScope) -> Array[SqlParam] {
  [
    Text(scope.tenant),
    Text(scope.subject),
    Text(scope.op_name),
    Blob(@utf8.encode(scope.key)),
  ]
}

///|
pub impl @wb.IdempotencyStore for TaskSqliteStore with fn begin(
  self,
  scope,
  digest,
  _ttl_ms,
) {
  guard self.pending is None else { raise @api.TaskError::StorageUnavailable }
  let db = open_db(self.path)
  defer (if self.pending is None { td_sqlite_close(db) })
  exec_sql(db, "BEGIN IMMEDIATE")
  let lookup =
    #|SELECT lower(hex(randomblob(16))), digest, status, payload_json
    #|FROM (SELECT 1)
    #|LEFT JOIN idempotency_receipts
    #|  ON tenant=? AND subject=? AND op_name=? AND idem_key=?
  let stmt = prepare_stmt(db, lookup, scope_params(scope))
  defer td_sqlite_finalize(stmt)
  guard td_sqlite_step(stmt) == SQLITE_ROW else {
    raise @api.TaskError::StorageUnavailable
  }
  let token = col_text(stmt, 0)
  if td_sqlite_column_type(stmt, 1) != SQLITE_NULL {
    let saved_digest = col_text(stmt, 1)
    if saved_digest != digest {
      return DigestMismatch
    }
    let saved_status = col_text(stmt, 2)
    let payload = col_text(stmt, 3)
    let outcome : @wb.ReplayOutcome = match saved_status {
      "violation" => OutputContractViolation
      "ok" =>
        Succeeded(
          @json.parse(payload) catch {
            _ => raise @api.TaskError::StorageUnavailable
          },
        )
      _ => raise @api.TaskError::StorageUnavailable
    }
    return Replay(@wb.StoredReplay::new(digest_sha256=digest, outcome~))
  }
  let lease = @wb.ReplayLease::new(scope~, token~)
  self.pending = Some({ db, lease, digest, })
  Claimed(lease)
}

///|
pub impl @wb.IdempotencyStore for TaskSqliteStore with fn complete(
  self,
  lease,
  stored,
) {
  guard self.pending is Some(tx) &&
    tx.lease == lease &&
    tx.digest == stored.digest_sha256 else {
    raise @api.TaskError::StorageUnavailable
  }
  self.pending = None
  defer td_sqlite_close(tx.db)
  let (status, payload) = match stored.outcome {
    Succeeded(v) => ("ok", v.stringify())
    OutputContractViolation => ("violation", "null")
  }
  if stored.outcome is OutputContractViolation {
    // The handler returned a value its own output schema rejects, so whatever it
    // wrote is unreadable by every reader of this contract: committing it would
    // poison `tasks_list` for good. Drop the handler's writes first, then record
    // the receipt alone in a clean transaction so the key stays claimed, and wake
    // nobody -- there is no committed change to report.
    if td_sqlite_get_autocommit(tx.db) == 0 {
      exec_sql(tx.db, "ROLLBACK")
    }
    exec_sql(tx.db, "BEGIN IMMEDIATE")
  } else {
    guard td_sqlite_get_autocommit(tx.db) == 0 else {
      raise @api.TaskError::StorageUnavailable
    }
  }
  let params = scope_params(tx.lease.scope)
  params.push(Text(tx.digest))
  params.push(Text(status))
  params.push(Text(payload))
  params.push(Int64((self.now_ms)()))
  run_stmt_done(
    tx.db,
    "INSERT INTO idempotency_receipts(tenant, subject, op_name, idem_key, digest, status, payload_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
    params,
    expect_changes=1,
  )
  exec_sql(tx.db, "COMMIT")
  if stored.outcome is Succeeded(_) {
    // Only a committed business change may wake subscribers: waking earlier would
    // make a subscriber read `change_log` before the rows are visible and silently
    // fall back to its 250 ms probe.
    self.hub.notify()
  }
}

///|
pub impl @wb.IdempotencyStore for TaskSqliteStore with fn abort(self, lease) {
  guard self.pending is Some(tx) && tx.lease == lease else {
    raise @api.TaskError::StorageUnavailable
  }
  self.pending = None
  defer td_sqlite_close(tx.db)
  // SQLite rolls a transaction back itself on some errors. Rolling back again
  // would raise and mask the business fault that got us here.
  if td_sqlite_get_autocommit(tx.db) == 0 {
    exec_sql(tx.db, "ROLLBACK")
  }
}

///|
pub impl @wb.IdempotencyStore for TaskSqliteStore with fn abandon(self, lease) {
  // Every mutation of this single-database store stays inside the uncommitted
  // SQLite transaction until `complete` runs `COMMIT`, so rolling back and
  // closing proves nothing persisted and frees the write lock immediately.
  if self.pending is Some(tx) && tx.lease == lease {
    self.pending = None
    defer td_sqlite_close(tx.db)
    ignore(td_sqlite_exec(tx.db, @utf8.encode("ROLLBACK")))
  }
}

///|
fn status_to_str(status : @api.TaskStatus) -> String {
  match status {
    Open => "open"
    InProgress => "in_progress"
    Blocked => "blocked"
    Done => "done"
  }
}

///|
fn parse_status(raw : String) -> @api.TaskStatus raise @api.TaskError {
  match raw {
    "open" => Open
    "in_progress" => InProgress
    "blocked" => Blocked
    "done" => Done
    _ => raise @api.TaskError::StorageUnavailable
  }
}

///|
const TASK_COLUMNS : String = "id, title, status, priority, needs_review, revision, updated_by, updated_at"

///|
fn row_to_task(stmt : SqliteStmt) -> @api.TaskItem raise @api.TaskError {
  {
    id: col_text(stmt, 0),
    title: col_text(stmt, 1),
    status: parse_status(col_text(stmt, 2)),
    priority: td_sqlite_column_int(stmt, 3),
    needs_review: td_sqlite_column_int(stmt, 4) != 0,
    revision: td_sqlite_column_int(stmt, 5),
    updated_by: col_text(stmt, 6),
    updated_at_ms: td_sqlite_column_int64(stmt, 7).to_double(),
  }
}

///|
fn read_task_on(
  db : SqliteDb,
  id : String,
) -> @api.TaskItem? raise @api.TaskError {
  let stmt = prepare_stmt(db, "SELECT \{TASK_COLUMNS} FROM tasks WHERE id=?", [
    Text(id),
  ])
  defer td_sqlite_finalize(stmt)
  let rc = td_sqlite_step(stmt)
  if rc == SQLITE_DONE {
    return None
  }
  guard rc == SQLITE_ROW else { raise @api.TaskError::StorageUnavailable }
  Some(row_to_task(stmt))
}

///|
/// The claim taken by `begin` is the only writable connection, and it is bound
/// to exactly one principal. Refusing any other caller keeps a replayed receipt
/// from being written under a different identity's transaction.
fn active_tx_db(
  self : TaskSqliteStore,
  p : @wb.Principal,
) -> SqliteDb raise @api.TaskError {
  guard self.pending is Some(tx) &&
    tx.lease.is_active() &&
    tx.lease.scope.tenant == p.tenant &&
    tx.lease.scope.subject == p.subject &&
    td_sqlite_get_autocommit(tx.db) == 0 else {
    raise @api.TaskError::StorageUnavailable
  }
  tx.db
}

///|
fn append_change(
  db : SqliteDb,
  kind~ : String,
  task_id~ : String,
  revision~ : Int32,
  actor~ : String,
  created_at~ : Int64,
) -> Unit raise @api.TaskError {
  run_stmt_done(
    db,
    "INSERT INTO change_log(kind, task_id, revision, actor, created_at) VALUES(?, ?, ?, ?, ?)",
    [Text(kind), Text(task_id), Int(revision), Text(actor), Int64(created_at)],
    expect_changes=1,
  )
}

///|
/// Cross-field rule the input schema cannot express: an open review blocks the
/// `done` transition.
fn guard_review(
  id : String,
  status : @api.TaskStatus,
  needs_review : Bool,
) -> Unit raise @api.TaskError {
  if status is Done && needs_review {
    raise @api.TaskError::ReviewPending(id~)
  }
}

///|
pub fn TaskSqliteStore::list_tasks(
  self : TaskSqliteStore,
  input : @api.TaskListInput,
) -> @api.TaskListOutput raise @api.TaskError {
  let db = open_db(self.path)
  defer td_sqlite_close(db)
  let clauses : Array[String] = []
  let params : Array[SqlParam] = []
  if input.status is Some(status) {
    clauses.push("status = ?")
    params.push(Text(status_to_str(status)))
  }
  if input.q is Some(raw) {
    let needle = raw.trim().to_owned()
    if !needle.is_empty() {
      // `instr` matches a literal substring; `LIKE` would let '%' or '_' in the
      // user's keyword silently match everything.
      clauses.push(
        "(instr(lower(title), lower(?)) > 0 OR instr(lower(id), lower(?)) > 0)",
      )
      params.push(Text(needle))
      params.push(Text(needle))
    }
  }
  let where_sql = if clauses.is_empty() {
    ""
  } else {
    " WHERE " + clauses.join(" AND ")
  }
  let stmt = prepare_stmt(
    db,
    "SELECT \{TASK_COLUMNS} FROM tasks\{where_sql} ORDER BY priority ASC, id ASC",
    params,
  )
  defer td_sqlite_finalize(stmt)
  let items : Array[@api.TaskItem] = []
  while true {
    let rc = td_sqlite_step(stmt)
    if rc == SQLITE_DONE {
      break
    }
    guard rc == SQLITE_ROW else { raise @api.TaskError::StorageUnavailable }
    items.push(row_to_task(stmt))
  }
  { items, }
}

///|
pub fn TaskSqliteStore::get_task(
  self : TaskSqliteStore,
  id : String,
) -> @api.TaskItem raise @api.TaskError {
  let db = open_db(self.path)
  defer td_sqlite_close(db)
  match read_task_on(db, id) {
    Some(task) => task
    None => raise @api.TaskError::NotFound(id~)
  }
}

///|
pub fn TaskSqliteStore::create_task(
  self : TaskSqliteStore,
  p : @wb.Principal,
  input : @api.TaskCreateInput,
) -> @api.TaskItem raise @api.TaskError {
  let db = active_tx_db(self, p)
  let id = "tsk_" + query_text(db, "SELECT lower(hex(randomblob(6)))", [])
  guard_review(id, input.status, input.needs_review)
  let now = (self.now_ms)()
  let title = input.title.trim().to_owned()
  run_stmt_done(
    db,
    "INSERT INTO tasks(id, title, status, priority, needs_review, revision, updated_by, updated_at) VALUES(?, ?, ?, ?, ?, 1, ?, ?)",
    [
      Text(id),
      Text(title),
      Text(status_to_str(input.status)),
      Int(input.priority),
      Int(if input.needs_review { 1 } else { 0 }),
      Text(p.subject),
      Int64(now),
    ],
    expect_changes=1,
  )
  append_change(
    db,
    kind="created",
    task_id=id,
    revision=1,
    actor=p.subject,
    created_at=now,
  )
  {
    id,
    title,
    status: input.status,
    priority: input.priority,
    needs_review: input.needs_review,
    revision: 1,
    updated_by: p.subject,
    updated_at_ms: now.to_double(),
  }
}

///|
pub fn TaskSqliteStore::update_task(
  self : TaskSqliteStore,
  p : @wb.Principal,
  input : @api.TaskUpdateInput,
) -> @api.TaskItem raise @api.TaskError {
  let db = active_tx_db(self, p)
  let current = match read_task_on(db, input.id) {
    Some(task) => task
    None => raise @api.TaskError::NotFound(id=input.id)
  }
  if input.expected_revision != current.revision {
    raise @api.TaskError::RevisionConflict(
      id=input.id,
      expected=input.expected_revision,
      actual=current.revision,
    )
  }
  guard_review(input.id, input.status, input.needs_review)
  let now = (self.now_ms)()
  let title = input.title.trim().to_owned()
  let next_revision = current.revision + 1
  run_stmt_done(
    db,
    "UPDATE tasks SET title=?, status=?, priority=?, needs_review=?, revision=?, updated_by=?, updated_at=? WHERE id=? AND revision=?",
    [
      Text(title),
      Text(status_to_str(input.status)),
      Int(input.priority),
      Int(if input.needs_review { 1 } else { 0 }),
      Int(next_revision),
      Text(p.subject),
      Int64(now),
      Text(input.id),
      Int(current.revision),
    ],
    expect_changes=1,
  )
  append_change(
    db,
    kind="updated",
    task_id=input.id,
    revision=next_revision,
    actor=p.subject,
    created_at=now,
  )
  {
    id: input.id,
    title,
    status: input.status,
    priority: input.priority,
    needs_review: input.needs_review,
    revision: next_revision,
    updated_by: p.subject,
    updated_at_ms: now.to_double(),
  }
}

///|
pub fn TaskSqliteStore::delete_task(
  self : TaskSqliteStore,
  p : @wb.Principal,
  input : @api.TaskDeleteInput,
) -> @api.TaskDeleteOutput raise @api.TaskError {
  let db = active_tx_db(self, p)
  let current = match read_task_on(db, input.id) {
    Some(task) => task
    None => raise @api.TaskError::NotFound(id=input.id)
  }
  if input.expected_revision != current.revision {
    raise @api.TaskError::RevisionConflict(
      id=input.id,
      expected=input.expected_revision,
      actual=current.revision,
    )
  }
  run_stmt_done(
    db,
    "DELETE FROM tasks WHERE id=? AND revision=?",
    [Text(input.id), Int(current.revision)],
    expect_changes=1,
  )
  append_change(
    db,
    kind="deleted",
    task_id=input.id,
    revision=current.revision,
    actor=p.subject,
    created_at=(self.now_ms)(),
  )
  { deleted_id: input.id, final_revision: current.revision, }
}
