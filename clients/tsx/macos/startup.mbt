// `--startup-probe`: the Step B startup budget, measured on the real binary.
//
// Timestamps come from `host_now_ns` (monotonic). `t0` is the first statement
// of `main`: dyld and process exec before it are not seen here, so
// `verify_b4_startup.mjs` also times spawn -> marker from outside.
// The first frame is the first Accepted frame after the bundle mounted, on the
// same recorder window the live verifier uses, with an `App` pointed at a live
// server. No native window or Metal surface is created.

///|
fn ms_since(t0 : UInt64) -> Double {
  (@mac.host_now_ns() - t0).to_double() / 1_000_000.0
}

///|
fn percentile(sorted : Array[Double], p : Double) -> Double {
  let at = ((sorted.length() - 1).to_double() * p).round().to_int()
  sorted[at]
}

///|
let init_iters : Int32 = 100

///|
fn run_startup_probe(args : Args, t0 : UInt64) -> Bool raise {
  let win : RecorderWindow = {
    discards: 0,
    ax_bytes: None,
    ax_packets: 0,
    ime_text: "",
    ime_marked_len: 0,
  }
  let app = App::new(args)
  defer app.dispose()
  let app_ready_ms = ms_since(t0)
  let mac = @mac.SignalMacHost::new(
    app.host,
    win,
    width_pt=1120.0,
    height_pt=720.0,
  )
  let shaper = @engine.DeterministicMetricsShaper::new()
  let deadline = now_ms() + 20_000UL
  while mac.stat(0) < 1 {
    if now_ms() > deadline {
      fail("no accepted frame within 20 s")
    }
    app.turn(() => mac.step(shaper) |> ignore, () => mac.needs_frame())
    |> ignore
  }
  let first_frame_ms = ms_since(t0)
  say("B4_FIRST_FRAME", { "host_ms": Json::number(first_frame_ms) })
  // Informational: the first frame that carries the server's list.
  while !(app.attached && app.ctl.feed().rows().length() > 0) {
    if now_ms() > deadline {
      fail("the live list never arrived")
    }
    app.turn(() => mac.step(shaper) |> ignore, () => mac.needs_frame())
    |> ignore
  }
  let list_ready_ms = ms_since(t0)
  // Runtime + context creation and teardown, cold iteration included.
  let samples : Array[Double] = []
  for _ in 0..<init_iters {
    let s = @mac.host_now_ns()
    let rt = @quickjs.JsRuntime::new()
    samples.push((@mac.host_now_ns() - s).to_double() / 1_000_000.0)
    rt.dispose() |> ignore
  }
  let first = samples[0]
  let raw = samples.copy()
  samples.sort()
  say("B4_STARTUP", {
    "app_ready_ms": Json::number(app_ready_ms),
    "first_frame_ms": Json::number(first_frame_ms),
    "list_ready_ms": Json::number(list_ready_ms),
    "init_iters": Json::number(init_iters.to_double()),
    "init_first_ms": Json::number(first),
    "init_samples_ms": Json::array(raw.map(x => Json::number(x))),
    "init_p50_ms": Json::number(percentile(samples, 0.5)),
    "init_p95_ms": Json::number(percentile(samples, 0.95)),
    "init_max_ms": Json::number(samples[samples.length() - 1]),
  })
  true
}

///|
/// `--startup-window`: the real `run_gui` path (AppContext, NSWindow, Metal
/// layer, text shaper, `App`, `SignalMacHost`, poll loop) up to the first
/// frame, then a clean exit. Marks, in ms since `main` entry:
/// context, window, shaper+show, metrics, app (bundle load + QuickJS init),
/// host, first_step (QuickJS mount + first frame build), first_accepted (the
/// window's Metal submit returned Accepted) and first_present, the gated
/// figure: the first nonzero `present_timestamps().first_present_ns`.
fn run_windowed_probe(args : Args, t0 : UInt64) -> Bool raise {
  let ctx = @mac.AppContext::new()
  defer ctx.destroy()
  let t_ctx = ms_since(t0)
  @element.check_nbax_v5(ctx.shell_caps())
  let win = @mac.NativeWindow::new(
    ctx,
    @utf8.encode("TaskDesk TSX · \{args.url}"),
    1120,
    720,
  )
  defer win.destroy()
  let t_win = ms_since(t0)
  let shaper = @mac.MacosTextShaper::for_window(ctx, win)
  win.show()
  let t_show = ms_since(t0)
  let (w_px, h_px, s) = win.metrics()
  let (w, h, scale) = if w_px > 0 && h_px > 0 && s > 0.0 {
    (Float::from_int(w_px) / s, Float::from_int(h_px) / s, s)
  } else {
    (1120.0, 720.0, 1.0)
  }
  let t_metrics = ms_since(t0)
  let app = App::new(args, width=w, height=h)
  defer app.dispose()
  let t_app = ms_since(t0)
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
  let t_host = ms_since(t0)
  mac.step(shaper) |> ignore
  app.after_step()
  let t_step = ms_since(t0)
  let deadline = now_ms() + 20_000UL
  let mut t_accepted = if mac.stat(0) >= 1 { ms_since(t0) } else { -1.0 }
  let mut resubmits = 0
  let mut first_present = 0UL
  while first_present == 0UL {
    if now_ms() > deadline {
      fail(
        "no presented frame within 20 s (accepted=\{mac.stat(0)}, skipped=\{win.present_timestamps().skipped_count})",
      )
    }
    let batch = ctx.poll_dispatch(wait_ms=1)
    ctx.ack_barrier(mac.process(batch))
    app.turn(() => mac.step(shaper) |> ignore, () => mac.needs_frame())
    |> ignore
    if t_accepted < 0.0 && mac.stat(0) >= 1 {
      t_accepted = ms_since(t0)
    }
    let tl = win.present_timestamps()
    first_present = tl.first_present_ns
    // QuartzCore reports presentedTime == 0 for the first drawables of a new
    // CAMetalLayer (`examples/workbench/p36_bench.mbt`): resubmit the frame
    // until the first real scanout, at most 12 times.
    if first_present == 0UL &&
      t_accepted >= 0.0 &&
      tl.skipped_count >= (resubmits + 1).to_uint64() &&
      resubmits < 12 {
      app.host.driver().scene().mark_dirty(@engine.dirty_paint)
      mac.step(shaper) |> ignore
      resubmits += 1
    }
  }
  let t_present = (first_present - t0).to_double() / 1_000_000.0
  say("B4W_FIRST_FRAME", { "host_ms": Json::number(t_present) })
  say("B4W_STARTUP", {
    "context_ms": Json::number(t_ctx),
    "window_ms": Json::number(t_win),
    "shaper_show_ms": Json::number(t_show),
    "metrics_ms": Json::number(t_metrics),
    "app_ms": Json::number(t_app),
    "host_ms": Json::number(t_host),
    "first_step_ms": Json::number(t_step),
    "first_accepted_ms": Json::number(t_accepted),
    "first_present_ms": Json::number(t_present),
    "resubmits": Json::number(resubmits.to_double()),
    "accepted_frames": Json::number(mac.stat(0).to_double()),
  })
  true
}
