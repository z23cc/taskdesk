#include <moonbit.h>
#include <sqlite3.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static char *dup_cstring(moonbit_bytes_t b) {
  int32_t len = Moonbit_array_length(b);
  char *out = (char *)malloc((size_t)len + 1);
  if (!out) return NULL;
  if (len > 0) memcpy(out, b, (size_t)len);
  out[len] = '\0';
  return out;
}

sqlite3 *td_sqlite_open(moonbit_bytes_t path_utf8, int32_t busy_timeout_ms) {
  char *cpath = dup_cstring(path_utf8);
  if (!cpath) return NULL;
  sqlite3 *db = NULL;
  int rc = sqlite3_open_v2(
      cpath,
      &db,
      SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
      NULL);
  free(cpath);
  if (rc != SQLITE_OK) {
    if (db) sqlite3_close(db);
    return NULL;
  }
  if (busy_timeout_ms > 0) {
    sqlite3_busy_timeout(db, busy_timeout_ms);
  }
  return db;
}

int32_t td_sqlite_db_is_null(sqlite3 *db) { return db == NULL ? 1 : 0; }

void td_sqlite_close(sqlite3 *db) {
  if (db) sqlite3_close_v2(db);
}

int32_t td_sqlite_exec(sqlite3 *db, moonbit_bytes_t sql_utf8) {
  if (!db) return SQLITE_MISUSE;
  char *csql = dup_cstring(sql_utf8);
  if (!csql) return SQLITE_NOMEM;
  int rc = sqlite3_exec(db, csql, NULL, NULL, NULL);
  free(csql);
  return rc;
}

sqlite3_stmt *td_sqlite_prepare(sqlite3 *db, moonbit_bytes_t sql_utf8) {
  if (!db) return NULL;
  int32_t len = Moonbit_array_length(sql_utf8);
  sqlite3_stmt *stmt = NULL;
  int rc = sqlite3_prepare_v2(db, (const char *)sql_utf8, len, &stmt, NULL);
  if (rc != SQLITE_OK) {
    if (stmt) sqlite3_finalize(stmt);
    return NULL;
  }
  return stmt;
}

int32_t td_sqlite_stmt_is_null(sqlite3_stmt *stmt) {
  return stmt == NULL ? 1 : 0;
}

void td_sqlite_finalize(sqlite3_stmt *stmt) {
  if (stmt) sqlite3_finalize(stmt);
}

// Exact byte-length UTF-8 text binding (never truncates at embedded NUL bytes).
int32_t td_sqlite_bind_text(sqlite3_stmt *stmt, int32_t idx, moonbit_bytes_t val) {
  int32_t len = Moonbit_array_length(val);
  const char *ptr = len > 0 ? (const char *)val : "";
  return sqlite3_bind_text(stmt, idx, ptr, len, SQLITE_TRANSIENT);
}

int32_t td_sqlite_bind_blob(sqlite3_stmt *stmt, int32_t idx, moonbit_bytes_t val) {
  int32_t len = Moonbit_array_length(val);
  const void *ptr = len > 0 ? (const void *)val : "";
  return sqlite3_bind_blob(stmt, idx, ptr, len, SQLITE_TRANSIENT);
}

int32_t td_sqlite_bind_int(sqlite3_stmt *stmt, int32_t idx, int32_t val) {
  return sqlite3_bind_int(stmt, idx, val);
}

int32_t td_sqlite_bind_int64(sqlite3_stmt *stmt, int32_t idx, int64_t val) {
  return sqlite3_bind_int64(stmt, idx, val);
}

int32_t td_sqlite_step(sqlite3_stmt *stmt) { return sqlite3_step(stmt); }

int32_t td_sqlite_column_type(sqlite3_stmt *stmt, int32_t col) {
  return sqlite3_column_type(stmt, col);
}

int32_t td_sqlite_column_int(sqlite3_stmt *stmt, int32_t col) {
  return sqlite3_column_int(stmt, col);
}

int64_t td_sqlite_column_int64(sqlite3_stmt *stmt, int32_t col) {
  return sqlite3_column_int64(stmt, col);
}

// Copies exact column byte length for both TEXT and BLOB columns.
// Order matters: SQLite documents that sqlite3_column_blob must be called before
// sqlite3_column_bytes, because a type conversion performed by the blob accessor
// can change the byte length the size accessor reports.
moonbit_bytes_t td_sqlite_column_bytes_copy(sqlite3_stmt *stmt, int32_t col) {
  const void *src = sqlite3_column_blob(stmt, col);
  if (!src) return moonbit_make_bytes(0, 0);
  int32_t len = sqlite3_column_bytes(stmt, col);
  if (len <= 0) return moonbit_make_bytes(0, 0);
  moonbit_bytes_t out = moonbit_make_bytes(len, 0);
  memcpy(out, src, (size_t)len);
  return out;
}

int32_t td_sqlite_changes(sqlite3 *db) { return db ? sqlite3_changes(db) : 0; }

int32_t td_sqlite_get_autocommit(sqlite3 *db) {
  return db ? sqlite3_get_autocommit(db) : 1;
}
