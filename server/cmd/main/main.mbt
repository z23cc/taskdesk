///|
/// Transport-level counters printed as one JSON line on `--report-stats`, so an
/// end-to-end script can prove graceful shutdown actually ran.
struct RuntimeStatsObserver {
  mut http_connections_opened : Int32
  mut http_connections_closed : Int32
  mut http_requests_completed : Int32
  mut http_timeouts : Int32
  mut http_shutdowns_completed : Int32
  mut stdio_frames_rejected : Int32
  mut stdio_requests_busy : Int32
  mut stdio_requests_cancelled : Int32
  mut stdio_backpressure : Int32
}

///|
fn RuntimeStatsObserver::new() -> RuntimeStatsObserver {
  {
    http_connections_opened: 0,
    http_connections_closed: 0,
    http_requests_completed: 0,
    http_timeouts: 0,
    http_shutdowns_completed: 0,
    stdio_frames_rejected: 0,
    stdio_requests_busy: 0,
    stdio_requests_cancelled: 0,
    stdio_backpressure: 0,
  }
}

///|
impl @rt.RuntimeObserver for RuntimeStatsObserver with fn on_event(self, event) {
  match event {
    HttpConnectionOpened(..) => self.http_connections_opened += 1
    HttpConnectionClosed(..) => self.http_connections_closed += 1
    HttpRequestCompleted(..) => self.http_requests_completed += 1
    HttpRequestTimedOut(..) => self.http_timeouts += 1
    HttpShutdownStarted(..) => ()
    HttpShutdownCompleted(..) => self.http_shutdowns_completed += 1
    StdioFrameRejected(..) => self.stdio_frames_rejected += 1
    StdioRequestBusy(..) => self.stdio_requests_busy += 1
    StdioRequestCancelled => self.stdio_requests_cancelled += 1
    StdioBackpressure(..) => self.stdio_backpressure += 1
  }
}

///|
fn RuntimeStatsObserver::to_json_line(self : RuntimeStatsObserver) -> String {
  Json::object({
    "runtime_stats": Json::object({
      "http_connections_opened": Json::number(
        self.http_connections_opened.to_double(),
      ),
      "http_connections_closed": Json::number(
        self.http_connections_closed.to_double(),
      ),
      "http_requests_completed": Json::number(
        self.http_requests_completed.to_double(),
      ),
      "http_timeouts": Json::number(self.http_timeouts.to_double()),
      "http_shutdowns_completed": Json::number(
        self.http_shutdowns_completed.to_double(),
      ),
      "stdio_frames_rejected": Json::number(
        self.stdio_frames_rejected.to_double(),
      ),
      "stdio_requests_busy": Json::number(self.stdio_requests_busy.to_double()),
      "stdio_requests_cancelled": Json::number(
        self.stdio_requests_cancelled.to_double(),
      ),
      "stdio_backpressure": Json::number(self.stdio_backpressure.to_double()),
    }),
  }).stringify() +
  "\n"
}

///|
const USAGE : String = "Usage: taskdesk-server (--http [--addr 127.0.0.1:0] | --stdio [--subject agent-stdio]) --db <SQLITE_FILE> [--report-stats]"

///|
/// A streaming `GET /events` subscriber would otherwise hold graceful shutdown
/// open for the full 30 s default, so SIGTERM is given a short, bounded drain.
const SHUTDOWN_GRACE_MS : Int32 = 1_500

///|
async fn main {
  let args = @env.args()
  let mut stdio_mode = false
  let mut db_path = ""
  let mut addr = "127.0.0.1:0"
  let mut subject = @srv.STDIO_SUBJECT
  let mut report_stats = false
  let mut i = 1
  while i < args.length() {
    match args[i] {
      "--stdio" => stdio_mode = true
      "--http" => stdio_mode = false
      "--db" =>
        if i + 1 < args.length() {
          db_path = args[i + 1]
          i += 1
        }
      "--addr" =>
        if i + 1 < args.length() {
          addr = args[i + 1]
          i += 1
        }
      "--subject" =>
        if i + 1 < args.length() {
          subject = args[i + 1]
          i += 1
        }
      "--report-stats" => report_stats = true
      _ => ()
    }
    i += 1
  }
  guard !db_path.is_empty() && db_path != ":memory:" else { fail(USAGE) }
  // Checked before the store is opened, so a mistyped subject cannot leave a
  // database file behind, and checked in both modes so `--subject` is never
  // silently ignored. A subject longer than the contract can carry would be
  // written into `TaskItem::updated_by` and rejected by its own output schema,
  // so this has to stop the launch rather than be truncated.
  guard @srv.stdio_identity(subject~) is Some(stdio_identity) else {
    @stdio.stderr.write(
      @utf8.encode(
        "error: --subject must be 1 to \{@srv.MAX_SUBJECT_LEN} characters after trimming whitespace\n" +
        USAGE +
        "\n",
      ),
    )
    @env.exit(2)
  }
  let hub = @hub.EventHub::new()
  let store = @db.TaskSqliteStore::open(db_path, now_ms=@async.now, hub~)
  let app = @srv.taskdesk_app()
  // `replay_ttl_ms=0` keeps every receipt forever: the desktop shows a receipt
  // history drawer, and a key must still replay after a crash and restart.
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let mcp = @srv.build_mcp(app, deps~)
  let observer = RuntimeStatsObserver::new()
  if stdio_mode {
    @rt.serve_stdio(
      @wb.StdioSession::new(mcp, identity=stdio_identity),
      store,
      config=@rt.StdioServerConfig::new(
        observer=observer as &@rt.RuntimeObserver,
      ),
    )
    if report_stats {
      @stdio.stderr.write(@utf8.encode(observer.to_json_line()))
    }
  } else {
    let router = @srv.build_router(app, deps~, mcp_mount=mcp.http_mount())
    let listener = @rt.NativeHttpServer::bind(
      router,
      store,
      addr~,
      config=@rt.HttpServerConfig::new(
        shutdown_grace_ms=SHUTDOWN_GRACE_MS,
        observer=observer as &@rt.RuntimeObserver,
      ),
    )
    defer listener.close()
    @stdio.stderr.write(
      @utf8.encode("Listening on http://127.0.0.1:\{listener.port()}\n"),
    )
    listener.serve_graceful(on_shutdown=() => {
      if report_stats {
        @async.protect_from_cancel(() => {
          @stdio.stderr.write(@utf8.encode(observer.to_json_line())) catch {
            _ => ()
          }
        })
      }
    })
  }
}
