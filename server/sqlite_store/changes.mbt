///|
/// One committed task mutation, as published to SSE subscribers.
#derive(Debug, Eq)
pub(all) struct ChangeRow {
  seq : Int64
  kind : String
  task_id : String
  revision : Int32
  actor : String
  created_at : Int64
}

///|
/// Serialized body of a `changed` SSE event.
pub fn ChangeRow::to_json(self : ChangeRow) -> Json {
  {
    "seq": Json::number(self.seq.to_double()),
    "kind": Json::string(self.kind),
    "task_id": Json::string(self.task_id),
    "revision": Json::number(self.revision.to_double()),
    "actor": Json::string(self.actor),
    "created_at": Json::number(self.created_at.to_double()),
  }
}

///|
/// Read-only cursor over `change_log`, owning one SQLite connection for the
/// lifetime of a single SSE stream. A separate connection per stream keeps the
/// 250 ms cross-process probe from reopening the database four times a second,
/// and WAL mode lets it read while another process holds the write lock.
pub struct ChangeReader {
  priv db : SqliteDb
  priv mut closed : Bool
}

///|
pub fn TaskSqliteStore::open_changes(
  self : TaskSqliteStore,
) -> ChangeReader raise @api.TaskError {
  { db: open_db(self.path), closed: false, }
}

///|
pub fn ChangeReader::close(self : ChangeReader) -> Unit {
  if !self.closed {
    self.closed = true
    td_sqlite_close(self.db)
  }
}

///|
/// Highest committed sequence number, or `0` for an empty change log.
pub fn ChangeReader::max_seq(self : ChangeReader) -> Int64 raise @api.TaskError {
  guard !self.closed else { raise @api.TaskError::StorageUnavailable }
  query_int64(self.db, "SELECT MAX(seq) FROM change_log", [])
}

///|
/// Next batch of changes strictly after `since`, in sequence order.
pub fn ChangeReader::read_since(
  self : ChangeReader,
  since : Int64,
  limit~ : Int32,
) -> Array[ChangeRow] raise @api.TaskError {
  guard !self.closed else { raise @api.TaskError::StorageUnavailable }
  let stmt = prepare_stmt(
    self.db,
    "SELECT seq, kind, task_id, revision, actor, created_at FROM change_log WHERE seq > ? ORDER BY seq LIMIT ?",
    [Int64(since), Int(limit)],
  )
  defer td_sqlite_finalize(stmt)
  let rows : Array[ChangeRow] = []
  while true {
    let rc = td_sqlite_step(stmt)
    if rc == SQLITE_DONE {
      break
    }
    guard rc == SQLITE_ROW else { raise @api.TaskError::StorageUnavailable }
    rows.push({
      seq: td_sqlite_column_int64(stmt, 0),
      kind: col_text(stmt, 1),
      task_id: col_text(stmt, 2),
      revision: td_sqlite_column_int(stmt, 3),
      actor: col_text(stmt, 4),
      created_at: td_sqlite_column_int64(stmt, 5),
    })
  }
  rows
}
