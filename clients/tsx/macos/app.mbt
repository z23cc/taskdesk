// TaskDesk TSX · macOS host.
//
//   taskdesk_tsx.exe --url http://127.0.0.1:8787 --token human-alice \
//     --bundle dist/app.bundle.js [--db taskdesk.db --server-bin server.exe]
//   taskdesk_tsx.exe --verify-live <base_url> --token <tok> --db <path> \
//     --server-bin <bin> --bundle <app.bundle.js>
//   taskdesk_tsx.exe --startup-probe <base_url> --token <tok> \
//     --bundle <app.bundle.js>

///|
struct Args {
  url : String
  token : String
  bundle : String
  db : String
  server_bin : String
  verify : Bool
  smoke : Bool
  harness : Bool
  probe : Bool
  probe_window : Bool
}

///|
fn parse_args(argv : Array[String]) -> Args {
  let mut url = "http://127.0.0.1:8787"
  let mut token = "human-alice"
  let mut bundle = "dist/app.bundle.js"
  let mut db = ""
  let mut server_bin = ""
  let mut verify = false
  let mut smoke = false
  let mut harness = false
  let mut probe = false
  let mut probe_window = false
  let mut i = 1
  while i < argv.length() {
    let value = if i + 1 < argv.length() { Some(argv[i + 1]) } else { None }
    match (argv[i], value) {
      ("--smoke", _) => smoke = true
      ("--harness", _) => harness = true
      ("--url", Some(v)) => {
        url = v
        i += 1
      }
      ("--verify-live", Some(v)) => {
        url = v
        verify = true
        i += 1
      }
      ("--startup-probe", Some(v)) => {
        url = v
        probe = true
        i += 1
      }
      ("--startup-window", Some(v)) => {
        url = v
        probe_window = true
        i += 1
      }
      ("--token", Some(v)) => {
        token = v
        i += 1
      }
      ("--bundle", Some(v)) => {
        bundle = v
        i += 1
      }
      ("--db", Some(v)) => {
        db = v
        i += 1
      }
      ("--server-bin", Some(v)) => {
        server_bin = v
        i += 1
      }
      _ => ()
    }
    i += 1
  }
  while url.has_suffix("/") {
    url = url.exact_view(start=0, end=url.length() - 1).to_owned()
  }
  {
    url,
    token,
    bundle,
    db,
    server_bin,
    verify,
    smoke,
    harness,
    probe,
    probe_window,
  }
}

///|
fn now_ms() -> UInt64 {
  @mac.host_now_ns() / 1_000_000UL
}

///|
/// One running slice: the host, the bundle, the controller and the network.
struct App {
  host : @runtime_abi.RuntimeHost
  qjs : @quickjs.QuickJsBundle
  bundle : ObservedBundle
  ctl : @shared.SliceController
  bridge_pool : @ob_macos.ClientPool
  bridge_wire : MacBridgeTransport
  list_pool : @ob_macos.ClientPool
  sse : SseLink
  trace_changes : Bool
  mut attached : Bool
}

///|
fn App::new(
  args : Args,
  width~ : Float = 1120.0,
  height~ : Float = 720.0,
) -> App raise {
  let driver = @signal.SceneDriver::new(
    @signal.Graph::new(),
    viewport_w=width,
    viewport_h=height,
  )
  let credentials = @transport.Credentials::bearer(args.token)
  let bridge = @runtime_bridge.RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin=args.url,
      tenant="local",
      subject=args.token,
    ),
    // Unique per process, so a later run never reuses a key the server already
    // bound to other arguments.
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="tsx-mac-\{@mac.host_now_ns()}"),
    ),
    credentials~,
  )
  let rc = if args.smoke && args.harness {
    register_smoke_ops(bridge)
  } else {
    @shared.register_taskdesk_ops(bridge)
  }
  if rc != 0 {
    fail("registering the TaskDesk operations failed (\{rc})")
  }
  let forms = @shared.TaskForms::new(bridge, clock=now_ms)
  let host = @runtime_abi.RuntimeHost::new(
    driver,
    @runtime_abi.HostConfig::new(
      contract_version=@shared.CONTRACT_VERSION,
      contract_sha256=@shared.CONTRACT_SHA256,
      platform="macos",
      write_only_fields=@shared.write_only_fields(),
    ),
    forms~,
  )
  @shared.register_styles(host)
  let ctl = @shared.SliceController::new(
    host,
    forms,
    @shared.TaskListFeed::new(credentials~),
  )
  ctl.configure_mcp(args.server_bin, args.db, (command, done) => {
    done(@mac.clipboard_set_text(command))
  })
  let qjs = @quickjs.QuickJsBundle::from_file(host, args.bundle)
  let bundle = ObservedBundle::new(qjs)
  bundle.ctl = Some(ctl)
  let loaded = host.load(bundle, qjs.row_templates_json())
  if loaded != 0 {
    fail("loading \{args.bundle} failed (\{loaded})")
  }
  let bridge_pool = @ob_macos.ClientPool::new(base_url=args.url)
  {
    host,
    qjs,
    bundle,
    ctl,
    bridge_pool,
    bridge_wire: {
      pool: bridge_pool,
      observe_smoke: args.smoke,
      review_messages: Map([]),
      audit_staged: false,
      write_key: "",
    },
    list_pool: @ob_macos.ClientPool::new(base_url=args.url),
    sse: SseLink::new(args.url, args.token),
    trace_changes: args.smoke && args.harness,
    attached: false,
  }
}

///|
/// The network side of one loop turn: the live link, then the bridge and the
/// list read. Returns `true` when the scene may have changed.
fn App::tick(self : App) -> Bool {
  let now = now_ms()
  self.sse.tick(self.ctl, now, trace=self.trace_changes)
  let changed = self.ctl.tick(self.bridge_wire, self.list_pool, now)
  if changed {
    self.publish_smoke_review_message()
  }
  changed
}

///|
/// Run after every step: the first one mounts the bundle, which is when the
/// controller finds the list and adds the banner.
fn App::after_step(self : App) -> Unit {
  if !self.attached && self.host.state() is Mounted {
    self.attached = true
    self.ctl.on_mounted()
    self.ctl.bind_validation_messages()
  }
}

///|
/// One loop turn after the window's input was processed. Input is drained
/// (and its field edits forwarded) by the first step, before the tick's form
/// sync, which wipes secret buffers the backend does not hold yet. A second
/// step presents what the tick changed, and only runs when it changed
/// something or the host still owes a frame. Returns the steps taken.
fn App::turn(self : App, step : () -> Unit, needs_frame : () -> Bool) -> Int32 {
  step()
  self.after_step()
  if self.tick() || needs_frame() {
    step()
    2
  } else {
    1
  }
}

///|
/// Whether the loop must keep polling the network instead of idling.
fn App::busy(self : App) -> Bool {
  self.ctl.active() ||
  self.bridge_pool.active() ||
  self.list_pool.active() ||
  self.sse.wants_tick()
}

///|
fn App::dispose(self : App) -> Unit {
  self.host.close() |> ignore
  self.sse.dispose()
  self.bridge_pool.dispose()
  self.list_pool.dispose()
}

///|
/// The windowed app: one native window around `SignalMacHost`.
fn run_gui(args : Args) -> Unit raise {
  let ctx = @mac.AppContext::new()
  defer ctx.destroy()
  @host.check_nbax_v5(ctx.shell_caps())
  let win = @mac.NativeWindow::new(
    ctx,
    @utf8.encode("TaskDesk TSX · \{args.url}"),
    1120,
    720,
  )
  defer win.destroy()
  let shaper = @mac.MacosTextShaper::for_window(ctx, win)
  win.show()
  let (w_px, h_px, s) = win.metrics()
  let (w, h, scale) = if w_px > 0 && h_px > 0 && s > 0.0 {
    (Float::from_int(w_px) / s, Float::from_int(h_px) / s, s)
  } else {
    (1120.0, 720.0, 1.0)
  }
  let app = App::new(args, width=w, height=h)
  defer app.dispose()
  let mac = @mac.SignalMacHost::new(
    app.host,
    win,
    width_pt=w,
    height_pt=h,
    scale~,
  )
  defer {
    let token = mac.quit_token()
    if token != 0UL {
      ctx.cancel_quit(token) |> ignore
    }
  }
  mac.step(shaper) |> ignore
  app.after_step()
  while !mac.exit_requested() {
    // Change events arrive on a background stream, not as window input, so a
    // live link caps the wait so the event loop can drain network updates.
    let wait = if app.busy() { mac.wait_ms().min(16) } else { mac.wait_ms() }
    let batch = ctx.poll_dispatch(wait_ms=wait)
    ctx.ack_barrier(mac.process(batch))
    if mac.exit_requested() {
      break
    }
    app.turn(() => mac.step(shaper) |> ignore, () => mac.needs_frame())
    |> ignore
  }
}

///|
fn main {
  let t0 = @mac.host_now_ns()
  let args = parse_args(@env.args())
  if args.probe_window {
    let ok = run_windowed_probe(args, t0) catch {
      error => {
        println("B4_FAIL \{error}")
        false
      }
    }
    @mac.host_flush_stdout()
    @env.exit(if ok { 0 } else { 1 })
    return
  }
  if args.probe {
    let ok = run_startup_probe(args, t0) catch {
      error => {
        println("B4_FAIL \{error}")
        false
      }
    }
    @mac.host_flush_stdout()
    @env.exit(if ok { 0 } else { 1 })
    return
  }
  if args.smoke {
    let ok = run_smoke(args) catch {
      error => {
        smoke_marker("SMOKE FAILED \{error}")
        false
      }
    }
    @env.exit(if ok { 0 } else { 1 })
    return
  }
  if args.verify {
    let ok = run_verify(args) catch {
      error => {
        println("B3_FAIL \{error}")
        false
      }
    }
    @mac.host_flush_stdout()
    @env.exit(if ok { 0 } else { 1 })
    return
  }
  run_gui(args) catch {
    error => {
      println("TaskDesk TSX exited with an error: \{error}")
      @env.exit(1)
    }
  }
}
