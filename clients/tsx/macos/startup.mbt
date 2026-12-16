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
let init_iters : Int = 100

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
  samples.sort()
  say("B4_STARTUP", {
    "app_ready_ms": Json::number(app_ready_ms),
    "first_frame_ms": Json::number(first_frame_ms),
    "list_ready_ms": Json::number(list_ready_ms),
    "init_iters": Json::number(init_iters.to_double()),
    "init_first_ms": Json::number(first),
    "init_p50_ms": Json::number(percentile(samples, 0.5)),
    "init_p95_ms": Json::number(percentile(samples, 0.95)),
    "init_max_ms": Json::number(samples[samples.length() - 1]),
  })
  true
}
