///|
#external
priv type SqliteDb

///|
#external
priv type SqliteStmt

///|
#borrow(path_utf8)
extern "C" fn td_sqlite_open(
  path_utf8 : Bytes,
  busy_timeout_ms : Int32,
) -> SqliteDb = "td_sqlite_open"

///|
extern "C" fn td_sqlite_db_is_null(db : SqliteDb) -> Int32 = "td_sqlite_db_is_null"

///|
extern "C" fn td_sqlite_close(db : SqliteDb) -> Unit = "td_sqlite_close"

///|
#borrow(sql_utf8)
extern "C" fn td_sqlite_exec(db : SqliteDb, sql_utf8 : Bytes) -> Int32 = "td_sqlite_exec"

///|
#borrow(sql_utf8)
extern "C" fn td_sqlite_prepare(db : SqliteDb, sql_utf8 : Bytes) -> SqliteStmt = "td_sqlite_prepare"

///|
extern "C" fn td_sqlite_stmt_is_null(stmt : SqliteStmt) -> Int32 = "td_sqlite_stmt_is_null"

///|
extern "C" fn td_sqlite_finalize(stmt : SqliteStmt) -> Unit = "td_sqlite_finalize"

///|
#borrow(val)
extern "C" fn td_sqlite_bind_text(
  stmt : SqliteStmt,
  idx : Int32,
  val : Bytes,
) -> Int32 = "td_sqlite_bind_text"

///|
#borrow(val)
extern "C" fn td_sqlite_bind_blob(
  stmt : SqliteStmt,
  idx : Int32,
  val : Bytes,
) -> Int32 = "td_sqlite_bind_blob"

///|
extern "C" fn td_sqlite_bind_int(
  stmt : SqliteStmt,
  idx : Int32,
  val : Int32,
) -> Int32 = "td_sqlite_bind_int"

///|
extern "C" fn td_sqlite_bind_int64(
  stmt : SqliteStmt,
  idx : Int32,
  val : Int64,
) -> Int32 = "td_sqlite_bind_int64"

///|
extern "C" fn td_sqlite_step(stmt : SqliteStmt) -> Int32 = "td_sqlite_step"

///|
extern "C" fn td_sqlite_column_type(stmt : SqliteStmt, col : Int32) -> Int32 = "td_sqlite_column_type"

///|
extern "C" fn td_sqlite_column_int(stmt : SqliteStmt, col : Int32) -> Int32 = "td_sqlite_column_int"

///|
extern "C" fn td_sqlite_column_int64(stmt : SqliteStmt, col : Int32) -> Int64 = "td_sqlite_column_int64"

///|
extern "C" fn td_sqlite_column_bytes_copy(
  stmt : SqliteStmt,
  col : Int32,
) -> Bytes = "td_sqlite_column_bytes_copy"

///|
extern "C" fn td_sqlite_changes(db : SqliteDb) -> Int32 = "td_sqlite_changes"

///|
extern "C" fn td_sqlite_get_autocommit(db : SqliteDb) -> Int32 = "td_sqlite_get_autocommit"

///|
const SQLITE_OK : Int32 = 0

///|
const SQLITE_ROW : Int32 = 100

///|
const SQLITE_DONE : Int32 = 101

///|
const SQLITE_NULL : Int32 = 5

///|
const BUSY_TIMEOUT_MS : Int32 = 5000

///|
priv enum SqlParam {
  Text(String)
  Blob(Bytes)
  Int(Int32)
  Int64(Int64)
}

///|
fn open_db(path : String) -> SqliteDb raise @api.TaskError {
  let db = td_sqlite_open(@utf8.encode(path), BUSY_TIMEOUT_MS)
  if td_sqlite_db_is_null(db) != 0 {
    raise @api.TaskError::StorageUnavailable
  }
  db
}

///|
fn exec_sql(db : SqliteDb, sql : String) -> Unit raise @api.TaskError {
  if td_sqlite_exec(db, @utf8.encode(sql)) != SQLITE_OK {
    raise @api.TaskError::StorageUnavailable
  }
}

///|
fn prepare_stmt(
  db : SqliteDb,
  sql : String,
  params : Array[SqlParam],
) -> SqliteStmt raise @api.TaskError {
  let stmt = td_sqlite_prepare(db, @utf8.encode(sql))
  if td_sqlite_stmt_is_null(stmt) != 0 {
    raise @api.TaskError::StorageUnavailable
  }
  for i = 0; i < params.length(); i = i + 1 {
    let idx = i + 1
    let rc = match params[i] {
      Text(s) => td_sqlite_bind_text(stmt, idx, @utf8.encode(s))
      Blob(b) => td_sqlite_bind_blob(stmt, idx, b)
      Int(n) => td_sqlite_bind_int(stmt, idx, n)
      Int64(n) => td_sqlite_bind_int64(stmt, idx, n)
    }
    if rc != SQLITE_OK {
      td_sqlite_finalize(stmt)
      raise @api.TaskError::StorageUnavailable
    }
  }
  stmt
}

///|
fn col_text(stmt : SqliteStmt, col : Int32) -> String raise @api.TaskError {
  let raw = td_sqlite_column_bytes_copy(stmt, col)
  @utf8.decode(raw) catch {
    _ => raise @api.TaskError::StorageUnavailable
  }
}

///|
/// Run a single-row `SELECT` and return its first column as text.
fn query_text(
  db : SqliteDb,
  sql : String,
  params : Array[SqlParam],
) -> String raise @api.TaskError {
  let stmt = prepare_stmt(db, sql, params)
  defer td_sqlite_finalize(stmt)
  guard td_sqlite_step(stmt) == SQLITE_ROW else {
    raise @api.TaskError::StorageUnavailable
  }
  col_text(stmt, 0)
}

///|
/// Run a single-row `SELECT` and return its first column as `Int64`, mapping a
/// `NULL` (for example `MAX(seq)` over an empty table) to `0`.
fn query_int64(
  db : SqliteDb,
  sql : String,
  params : Array[SqlParam],
) -> Int64 raise @api.TaskError {
  let stmt = prepare_stmt(db, sql, params)
  defer td_sqlite_finalize(stmt)
  guard td_sqlite_step(stmt) == SQLITE_ROW else {
    raise @api.TaskError::StorageUnavailable
  }
  if td_sqlite_column_type(stmt, 0) == SQLITE_NULL {
    0L
  } else {
    td_sqlite_column_int64(stmt, 0)
  }
}

///|
fn run_stmt_done(
  db : SqliteDb,
  sql : String,
  params : Array[SqlParam],
  expect_changes~ : Int32,
) -> Unit raise @api.TaskError {
  let stmt = prepare_stmt(db, sql, params)
  defer td_sqlite_finalize(stmt)
  guard td_sqlite_step(stmt) == SQLITE_DONE &&
    (expect_changes < 0 || td_sqlite_changes(db) == expect_changes) else {
    raise @api.TaskError::StorageUnavailable
  }
}
