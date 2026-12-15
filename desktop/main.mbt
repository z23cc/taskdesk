// TaskDesk · macOS native human-and-agent task desk.
//
//   taskdesk_desktop.exe --url http://127.0.0.1:8787 --db ./taskdesk.db \
//     --server-bin ./server.exe [--token human-alice] [--smoke]

///|
struct DeskArgs {
  url : String
  db : String
  server_bin : String
  token : String
  smoke : Bool
  /// Set only by `scripts/verify_desktop_e2e.py`. The three cross-process
  /// checks need a drop proxy in front of the server and an external agent
  /// driven in step with the run, neither of which a bare `--smoke` has; those
  /// steps are reported as skipped rather than failed.
  harness : Bool
}

///|
fn parse_cli(args : Array[String]) -> DeskArgs {
  let mut url = "http://127.0.0.1:8787"
  let mut db = "./taskdesk.db"
  let mut server_bin = "./server.exe"
  let mut token = "human-alice"
  let mut smoke = false
  let mut harness = false
  let mut i = 1
  while i < args.length() {
    let takes_value = i + 1 < args.length()
    match args[i] {
      "--url" =>
        if takes_value {
          url = args[i + 1]
          i += 1
        }
      "--db" =>
        if takes_value {
          db = args[i + 1]
          i += 1
        }
      "--server-bin" =>
        if takes_value {
          server_bin = args[i + 1]
          i += 1
        }
      "--token" =>
        if takes_value {
          token = args[i + 1]
          i += 1
        }
      "--smoke" => smoke = true
      "--harness" => harness = true
      _ => ()
    }
    i += 1
  }
  // Normalized here and nowhere else: the origin reaches the REST transport, the
  // SSE link and the `IntentScope` separately, so normalizing it at any of those
  // three would leave the others disagreeing about what one server is called.
  { url: normalize_base_url(url), db, server_bin, token, smoke, harness, }
}

///|
fn main {
  let args = parse_cli(@env.args())
  if args.smoke {
    run_smoke(args) catch {
      error => {
        println("[taskdesk] SMOKE FAILED: \{error}")
        @macos.host_flush_stdout()
        @env.exit(1)
      }
    }
    return
  }
  let state = build_state(
    base_url=args.url,
    db_path=args.db,
    server_bin=args.server_bin,
    token=args.token,
    trace=false,
  )
  defer {
    state.sse.dispose()
    state.pool.dispose()
  }
  let app : @element.App[DeskState, DeskMsg] = {
    update: desk_update,
    view: desk_view,
    // The window size decides how tall the two scrolling panes are, so a resize
    // has to reach the state or the panes keep the size they were built at.
    on_host: signal => {
      match signal {
        ViewportChanged(_, h_px, scale) => Some(Viewport(h_px, scale))
        AppearanceChanged(is_dark) => Some(SetDark(is_dark))
        _ => None
      }
    },
  }
  // Zero-spin: the source does the transport, SSE and backoff work, and only
  // asks for a frame when something actually changed. `active` keeps the host's
  // wait capped while the SSE link is live or waiting to reconnect, because an
  // event arriving on the background stream is not OS input and would otherwise
  // go unnoticed until the user touched the window.
  let source : @element.WindowSource[DeskState, DeskMsg] = @element.WindowSource::new(
    desk => if desk.tick(now_ms()) { Message(Tick) } else { Waiting },
    active=() => {
      state.pool.active() ||
      !state.driver.in_flight().is_empty() ||
      state.sse.wants_tick()
    },
  )
  @macos.run(
    app,
    state,
    source~,
    title="TaskDesk · Human × Agent",
    width=1120,
    height=720,
    nbax_v2=true,
    nbax_v3=true,
    nbax_v4=true,
    nbax_v5=true,
  ) catch {
    error => {
      println("TaskDesk exited with an error: \{error}")
      @env.exit(1)
    }
  }
}
