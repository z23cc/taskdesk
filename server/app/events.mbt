///|
/// Keep-alive comment interval. A macOS `SseClient` pairs this with a 45 s
/// low-speed abort so a half-open TCP connection is always detected.
pub const SSE_HEARTBEAT_MS : Int32 = 15_000

///|
/// Cross-process watermark probe interval. An independent `--stdio` MCP process
/// commits straight into the same SQLite file, so its writes are invisible to the
/// in-process `EventHub` and only this probe can see them.
pub const SSE_PROBE_MS : Int32 = 250

///|
/// Rows per `change_log` query. The stream keeps draining until a short batch
/// comes back, so a long backlog does not trickle out at one batch per probe.
pub const SSE_BATCH : Int32 = 64

///|
/// Replaying more than this many missed changes one by one is slower than a full
/// `tasks_list` refresh, so the client is told to resynchronize instead.
pub const SSE_MAX_CATCHUP : Int64 = 500L

///|
/// Where a subscriber asked to resume from.
priv enum Cursor {
  /// Absent or empty: start at the current watermark and report only what
  /// happens next. A client that has never connected has nothing to catch up on,
  /// so this is not a gap and must not trigger a resync.
  Latest
  /// A well-formed sequence number.
  At(Int64)
  /// Present but unusable; the client is told to resynchronize.
  Invalid
}

///|
/// Parse a decimal sequence number. A signed or junk-padded value is `Invalid`
/// rather than silently clamped, and so is one that cannot fit in `Int64` -- the
/// check is exact, so every representable sequence number and any number of
/// leading zeros still parse.
fn parse_cursor(text : String) -> Cursor {
  let mut acc = 0L
  for ch in text {
    let code = ch.to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return Invalid
    }
    let digit = (code - '0'.to_int()).to_int64()
    if acc > (@int64.MAX_VALUE - digit) / 10L {
      return Invalid
    }
    acc = acc * 10L + digit
  }
  At(acc)
}

///|
/// `Last-Event-ID` wins over the `since` query parameter: a reconnecting client
/// resends the header automatically, and it reflects what it actually received.
///
/// An *empty* header is not a cursor at all, though. Browsers and proxies send
/// `Last-Event-ID:` with no value on a first connection, and treating that as a
/// present-but-unusable cursor would both shadow an explicit `?since=` and answer
/// a resync to a client that has no gap to close.
fn request_cursor(req : @wb.HttpRequest) -> Cursor {
  let header = match req.header("last-event-id") {
    Some(raw) => raw.trim().to_owned()
    None => ""
  }
  if !header.is_empty() {
    return parse_cursor(header)
  }
  for pair in req.query {
    let (name, value) = pair
    if name == "since" {
      let since = value.trim().to_owned()
      if !since.is_empty() {
        return parse_cursor(since)
      }
    }
  }
  Latest
}

///|
async fn emit(
  sink : &@wb.BodySink,
  data : String,
  event~ : String,
  id~ : String,
) -> Unit {
  sink.write(@wb.SseEvent::new(data, event~, id~).encode())
}

///|
/// Stream `change_log` entries until the client disconnects.
///
/// Each iteration reads the hub's commit counter *before* querying, so a commit
/// that lands between the query and the wait is seen as a version change instead
/// of being lost until the next probe.
async fn stream_changes(
  reader : @db.ChangeReader,
  hub : @hub.EventHub,
  sink : &@wb.BodySink,
  requested : Cursor,
) -> Unit {
  let head = reader.max_seq()
  let mut cursor = head
  let resync_reason = match requested {
    Latest => None
    Invalid => Some("cursor_invalid")
    At(seq) =>
      if seq > head {
        Some("cursor_ahead_of_log")
      } else if head - seq > SSE_MAX_CATCHUP {
        Some("too_far_behind")
      } else {
        cursor = seq
        None
      }
  }
  if resync_reason is Some(reason) {
    // `id` carries the watermark so the client's next reconnect resumes here
    // instead of replaying the same gap again.
    emit(
      sink,
      Json::object({
        "seq": Json::number(head.to_double()),
        "reason": Json::string(reason),
      }).stringify(),
      event="resync",
      id=head.to_string(),
    )
  }
  sink.flush()
  for ;; {
    let seen = hub.version()
    for ;; {
      let rows = reader.read_since(cursor, limit=SSE_BATCH)
      if rows.is_empty() {
        break
      }
      for row in rows {
        emit(
          sink,
          row.to_json().stringify(),
          event="changed",
          id=row.seq.to_string(),
        )
        cursor = row.seq
      }
      sink.flush()
      if rows.length() < SSE_BATCH {
        break
      }
    }
    hub.wait_for_change(seen, timeout_ms=SSE_PROBE_MS)
  }
}

///|
/// `GET /events`: authenticated Server-Sent Events over the committed change log.
pub fn register_events_route(router : @wb.Router[@db.TaskSqliteStore]) -> Unit {
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/events",
      reason="Live task change stream fed by the committed change_log watermark, so writes from independent --stdio MCP processes are delivered too",
      access=Authenticated(["tasks:read"]),
      handler=(store, _principal, req, _params) => {
        let requested = request_cursor(req)
        // The reader is opened *inside* the producer, not here. Returning the
        // response does not guarantee the producer ever runs -- a client that
        // resets the connection during the response handshake makes the runtime
        // skip it -- and a reader opened out here would then never reach its
        // `defer`, stranding one `sqlite3*` and its descriptors for the life of
        // the process.
        @wb.HttpResponse::sse(sink => {
          let reader = store.open_changes() catch {
            _ => {
              // The 200 and its headers are already on the wire by the time the
              // producer runs, so a problem document is no longer possible. Say
              // so in band -- and carry no `id`, which would otherwise overwrite
              // the client's resume cursor with a sequence it never received.
              sink.write(
                @wb.SseEvent::new(
                  Json::object({
                    "code": Json::string("task.storage_unavailable"),
                    "message": Json::string(
                      "The SQLite task store is temporarily unavailable.",
                    ),
                    "hint": Json::string(
                      "Reconnect to resubscribe; GET /ping reports service liveness.",
                    ),
                  }).stringify(),
                  // Not `error`: that is `EventSource`'s own built-in event, and
                  // a browser client would deliver this payload to `onerror`
                  // mixed in with transport failures it must handle differently.
                  event="unavailable",
                ).encode(),
              )
              sink.flush()
              return
            }
          }
          defer reader.close()
          @rt.run_sse_with_heartbeat(sink, heartbeat_ms=SSE_HEARTBEAT_MS, s => {
            stream_changes(reader, store.hub(), s, requested)
          })
        })
      },
    ),
  )
}
