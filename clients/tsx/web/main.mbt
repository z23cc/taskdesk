// The Web (Wasm-GC) host of the TaskDesk TSX slice: the same `shared`
// adapter as macOS, behind NativeBit's `SignalWebDriver`. `web/app.mjs` loads
// it through `startTsxApp`, wires the two `connectHttpGroup` pools and the
// change stream, and keeps the bearer token on the JS side: it is added to
// each request's headers there and never enters this module.

///|
/// Idempotency keys unique to one page load. The page supplies the prefix
/// through `td_init` before any write can start.
priv struct PageKeys {
  mut prefix : String
  mut n : UInt64
}

///|
impl @headless.ReplayKeySource for PageKeys with fn next_key(self) {
  self.n = self.n + 1UL
  "\{self.prefix}-\{self.n}"
}

///|
let page_keys : PageKeys = { prefix: "", n: 0UL, }

///|
/// Milliseconds on the page's monotonic clock, fed by `td_now`.
let clock : Ref[UInt64] = Ref(0UL)

///|
let bridge : @runtime_bridge.RuntimeBridge = {
  let b = @runtime_bridge.RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="taskdesk-web",
      tenant="local",
      subject="web",
    ),
    keys=@headless.KeyMint::new(page_keys),
  )
  @shared.register_taskdesk_ops(b) |> ignore
  b
}

///|
let forms : @shared.TaskForms = @shared.TaskForms::new(bridge, clock=() => {
  clock.val
})

///|
let ax_rev : Ref[UInt32] = Ref(0U)

///|
/// The accepted frame's NBAX v5 packet, as `NativeWindow::publish_ax` sends it
/// on macOS.
fn encode_ax(d : @signal.SceneDriver) -> @host.AxEncodedPacket? {
  guard d.encode_ax_packet_v5(ax_rev.val + 1U) is Some(bytes) else {
    return None
  }
  ax_rev.val = ax_rev.val + 1U
  Some({
    bytes,
    rev: ax_rev.val,
    external_values: [],
    next_published_values: {},
    tree_truncated: false,
    str_truncated: false,
  })
}

///|
let driver : @web_signal.SignalWebDriver = @web_signal.SignalWebDriver::new(
  @runtime_abi.RuntimeHost::new(
    @signal.SceneDriver::new(@signal.Graph::new()),
    @runtime_abi.HostConfig::new(
      contract_version=@shared.CONTRACT_VERSION,
      contract_sha256=@shared.CONTRACT_SHA256,
      platform="web",
      write_only_fields=@shared.write_only_fields(),
    ),
    forms~,
  ),
  ax_encoder=encode_ax,
)

///|
let ctl : @shared.SliceController = @shared.SliceController::new(
  driver.host(),
  forms,
  @shared.TaskListFeed::new(credentials=@transport.Credentials::none()),
)

///|
fn init {
  @shared.register_styles(driver.host())
}

///|
/// The bridge's pool and the list read's pool, created by `td_init` once the
/// page knows its origin. Two pools, because a pool treats any ticket its
/// caller does not name as cancelled.
let pools : Ref[(@ob_web.WebPool, @ob_web.WebPool)?] = Ref(None)

///|
let mounted : Ref[Bool] = Ref(false)

///|
/// Script events seen inside a bundle call, applied after the step.
let pending_selection : Ref[String?] = Ref(None)

///|
let pending_stress : Ref[Bool?] = Ref(None)

///|
/// Gives the slice its origin (for absolute request URLs) and the page's
/// idempotency key prefix. Returns `0`, or `-1` if called twice.
#export_name("td_init")
pub fn td_init(origin : String, key_prefix : String) -> Int32 {
  guard pools.val is None && key_prefix != "" else { return -1 }
  page_keys.prefix = key_prefix
  pools.val = Some(
    (
      @ob_web.WebPool::new(base_url=origin),
      @ob_web.WebPool::new(base_url=origin),
    ),
  )
  0
}

///|
#export_name("td_now")
pub fn td_now(ms : Double) -> Unit {
  if ms > 0.0 {
    clock.val = ms.to_uint64()
  }
}

///|
/// Whether the slice has work the next frame can do. Waiting is not: a
/// request on the wire wakes the page when its reply lands, and a list retry
/// delay is armed as a timer (`td_next_wakeup_ms`).
#export_name("td_busy")
pub fn td_busy() -> Int32 {
  let busy = match pools.val {
    Some((b, l)) =>
      b.has_completed() ||
      l.has_completed() ||
      // A write the bridge holds back (a replay after `retry_after`) is not
      // on the wire yet, and the bridge exposes no due time to wait for.
      (ctl.writes_in_flight() && b.request_count() == 0)
    None => false
  }
  (busy || ctl.needs_immediate_tick(clock.val)).to_int()
}

///|
/// Milliseconds until a list read waiting out its retry delay may start, or
/// `-1` when none is waiting.
#export_name("td_next_wakeup_ms")
pub fn td_next_wakeup_ms() -> Int32 {
  ctl.next_retry_in_ms(clock.val)
}

///|
/// One server-sent event of `/events`: `changed`, `resync` or `overflow`.
#export_name("td_sse_event")
pub fn td_sse_event(kind : String, id : String) -> Unit {
  match kind {
    "changed" | "resync" | "overflow" => ctl.on_change_event(id)
    _ => ()
  }
}

///|
/// The change stream's state: `live`, `connecting`, `retrying` or `revoked`.
#export_name("td_sse_link")
pub fn td_sse_link(state : String) -> Unit {
  ctl.on_link(state)
}

///|
/// A non-secret snapshot of the slice, for acceptance harnesses.
#export_name("td_state")
pub fn td_state() -> String {
  ctl.state_json()
}

///|
#export_name("td_selected_key")
pub fn td_selected_key() -> String {
  ctl.selected()
}

///|
#export_name("td_action")
pub fn td_action(action : String, payload : String) -> Unit {
  match action {
    "select_task" => pending_selection.val = Some(payload)
    "open_palette" => forms.reset_palette_query()
    _ => ctl.on_shell_action(action)
  }
}

///|
#export_name("td_configure_mcp")
pub fn td_configure_mcp(server : String, db : String) -> Unit {
  ctl.configure_mcp(server, db, (text, complete) => {
    driver.copy_text(text, complete)
  })
}

///|
#export_name("td_edit_form")
pub fn td_edit_form() -> Int32 {
  ctl.edit_form()
}

///|
/// The edit form's draft value at `pointer` (readable fields only).
#export_name("td_field")
pub fn td_field(pointer : String) -> String {
  let form = ctl.edit_form()
  if form > 0 {
    @runtime_abi.FormPort::read_field(forms, form, pointer)
  } else {
    ""
  }
}

// -- lifecycle -----------------------------------------------------------------

///|
#export_name("nb_tsx_mount")
pub fn nb_tsx_mount(templates : String, primary_mod : Int32) -> Int32 {
  driver.set_primary_mod(primary_mod.reinterpret_as_uint())
  driver.mount_bundle(templates)
}

///|
#export_name("nb_tsx_sync_input")
pub fn nb_tsx_sync_input() -> Int32 {
  driver.sync_input()
}

///|
#export_name("nb_tsx_dispatch_activation")
pub fn nb_tsx_dispatch_activation() -> Int32 {
  driver.host().dispatch_activation("copy_mcp")
}

///|
#export_name("nb_tsx_finish_copy")
pub fn nb_tsx_finish_copy(id : Int32, code : Int32, generation : Int32) -> Unit {
  driver.finish_copy(id, code, generation)
}

///|
/// A frame, then the slice's own tick: the order matters, since the tick's
/// form sync wipes secret buffers the backend does not hold yet, and the
/// frame is what forwards a pending secret edit to the backend.
#export_name("nb_tsx_step")
pub fn nb_tsx_step(w : Float, h : Float, dpr : Float) -> Int32 {
  let demand = driver.step(w, h, dpr)
  if demand < 0 {
    return demand
  }
  let host = driver.host()
  if !mounted.val && host.state() is Mounted {
    mounted.val = true
    ctl.on_mounted()
    ctl.bind_validation_messages()
  }
  let mut applied = false
  if pending_stress.val is Some(on) {
    pending_stress.val = None
    ctl.on_stress(on)
    applied = true
  }
  if pending_selection.val is Some(key) {
    pending_selection.val = None
    ctl.on_selected(key)
    applied = true
  }
  let busy = td_busy() != 0
  let scene_driver = host.driver()
  let ax_before = scene_driver.ax_revision()
  let changed = match pools.val {
    Some((b, l)) => ctl.tick(b, l, clock.val)
    None => false
  }
  // An AX-only change (a field error's `invalid` state) dirties no frame, and
  // NBAX packets are published only with an accepted frame: ask for one.
  if scene_driver.ax_revision() != ax_before {
    scene_driver.scene().mark_dirty(@engine.dirty_paint)
  }
  // The tick ran after this frame: whatever it changed (rows, the banner,
  // widgets reloaded by the form sync) needs the next one.
  if changed || applied || busy || td_busy() != 0 || driver.needs_frame() {
    if demand > 0 {
      demand
    } else {
      1
    }
  } else {
    demand
  }
}

///|
#export_name("nb_tsx_stat")
pub fn nb_tsx_stat(kind : Int32) -> Int32 {
  driver.stat(kind)
}

///|
#export_name("nb_tsx_dispose")
pub fn nb_tsx_dispose() -> Int32 {
  match pools.val {
    Some((b, l)) => {
      b.dispose()
      l.dispose()
    }
    None => ()
  }
  driver.dispose()
}

///|
#export_name("nb_tsx_request_work")
pub fn nb_tsx_request_work() -> Unit {
  driver.request_bundle_work()
}

// -- input -----------------------------------------------------------------------

///|
#export_name("nb_tsx_push_pointer")
pub fn nb_tsx_push_pointer(
  x : Float,
  y : Float,
  phase : Int32,
  button : Int32,
  _mods : Int32,
  _seq : Int32,
) -> Unit {
  driver.push_pointer(x, y, phase, button)
}

///|
#export_name("nb_tsx_push_scroll")
pub fn nb_tsx_push_scroll(
  x : Float,
  y : Float,
  dx : Float,
  dy : Float,
  precise : Int32,
  phase : Int32,
  momentum : Int32,
  now : Double,
) -> Unit {
  driver.push_scroll(x, y, dx, dy, precise, phase, momentum, now)
}

///|
#export_name("nb_tsx_push_key")
pub fn nb_tsx_push_key(
  vk : Int32,
  mods : Int32,
  phase : Int32,
  composing : Int32,
  unmod_text : String,
  insert_text : String,
) -> Int32 {
  driver.push_key(vk, mods, phase, composing, unmod_text, insert_text)
}

///|
#export_name("nb_tsx_push_ime_marked")
pub fn nb_tsx_push_ime_marked(
  text : String,
  sel_start : Int32,
  sel_len : Int32,
  clause_start : Int32,
  clause_len : Int32,
  clause_style : Int32,
) -> Unit {
  driver.push_ime_marked(
    text, sel_start, sel_len, clause_start, clause_len, clause_style,
  )
}

///|
#export_name("nb_tsx_push_ime_commit")
pub fn nb_tsx_push_ime_commit(text : String) -> Unit {
  driver.push_ime_commit(text)
}

///|
#export_name("nb_tsx_push_ime_unmark")
pub fn nb_tsx_push_ime_unmark() -> Unit {
  driver.push_ime_unmark()
}

///|
#export_name("nb_tsx_push_paste")
pub fn nb_tsx_push_paste(text : String) -> Unit {
  driver.push_paste(text)
}

///|
/// An AX action from the DOM mirror. `encode_ax` publishes NBAX `packed_id`s
/// (as the macOS window does), so the mirror names nodes by packed id, not
/// by scene key.
#export_name("nb_tsx_push_ax_action")
pub fn nb_tsx_push_ax_action(
  kind : Int32,
  lo : Int32,
  hi : Int32,
  value : String,
) -> Unit {
  let packed = (hi.reinterpret_as_uint().to_uint64() << 32) |
    lo.reinterpret_as_uint().to_uint64()
  driver.host().driver().push_ax_action_packed(kind, packed, value~) |> ignore
}

///|
#export_name("nb_tsx_font_ready")
pub fn nb_tsx_font_ready() -> Unit {
  driver.font_ready()
}

// -- the frozen ABI v1 surface for app.bundle.js ------------------------------

///|
#export_name("nb_rt_bind_focus_scope")
pub fn nb_rt_bind_focus_scope(
  scope : Int32,
  node : Int32,
  flags : Int32,
) -> Int32 {
  driver.nb_rt_bind_focus_scope(scope, node, flags)
}

///|
#export_name("nb_rt_bind_keymap")
pub fn nb_rt_bind_keymap(scope : Int32, node : Int32, table : Int32) -> Int32 {
  driver.nb_rt_bind_keymap(scope, node, table)
}

///|
#export_name("nb_rt_bind_field")
pub fn nb_rt_bind_field(
  scope : Int32,
  parent : Int32,
  form : Int32,
  pointer : String,
  widget : Int32,
) -> Int32 {
  driver.nb_rt_bind_field(scope, parent, form, pointer, widget)
}

///|
#export_name("nb_rt_bind_secret_field")
pub fn nb_rt_bind_secret_field(
  scope : Int32,
  parent : Int32,
  form : Int32,
  pointer : String,
) -> Int32 {
  driver.nb_rt_bind_secret_field(scope, parent, form, pointer)
}

///|
#export_name("nb_rt_close_form")
pub fn nb_rt_close_form(form : Int32) -> Int32 {
  driver.nb_rt_close_form(form)
}

///|
#export_name("nb_rt_create_box")
pub fn nb_rt_create_box(
  scope : Int32,
  parent : Int32,
  key_lo : Int32,
  key_hi : Int32,
  style_id : Int32,
) -> Int32 {
  driver.nb_rt_create_box(scope, parent, key_lo, key_hi, style_id)
}

///|
#export_name("nb_rt_create_text")
pub fn nb_rt_create_text(
  scope : Int32,
  parent : Int32,
  key_lo : Int32,
  key_hi : Int32,
  text : String,
  style_id : Int32,
) -> Int32 {
  driver.nb_rt_create_text(scope, parent, key_lo, key_hi, text, style_id)
}

///|
#export_name("nb_rt_form_status_json")
pub fn nb_rt_form_status_json(form : Int32) -> String {
  driver.nb_rt_form_status_json(form)
}

///|
#export_name("nb_rt_mount_vlist")
pub fn nb_rt_mount_vlist(
  scope : Int32,
  parent : Int32,
  key_lo : Int32,
  key_hi : Int32,
  template_id : String,
  viewport_h : Double,
) -> Int32 {
  driver.nb_rt_mount_vlist(
    scope, parent, key_lo, key_hi, template_id, viewport_h,
  )
}

///|
#export_name("nb_rt_open_form")
pub fn nb_rt_open_form(
  op_name : String,
  base_revision : String,
  seed_json : String,
) -> Int32 {
  driver.nb_rt_open_form(op_name, base_revision, seed_json)
}

///|
#export_name("nb_rt_register_action")
pub fn nb_rt_register_action(
  scope : Int32,
  node : Int32,
  name : String,
) -> Int32 {
  driver.nb_rt_register_action(scope, node, name)
}

///|
#export_name("nb_rt_resolve_conflict")
pub fn nb_rt_resolve_conflict(form : Int32, action : Int32) -> Int32 {
  driver.nb_rt_resolve_conflict(form, action)
}

///|
#export_name("nb_rt_resolve_frozen")
pub fn nb_rt_resolve_frozen(intent : Int32, action : Int32) -> Int32 {
  driver.nb_rt_resolve_frozen(intent, action)
}

///|
#export_name("nb_rt_scope_child")
pub fn nb_rt_scope_child(parent_scope : Int32) -> Int32 {
  driver.nb_rt_scope_child(parent_scope)
}

///|
#export_name("nb_rt_scope_dispose")
pub fn nb_rt_scope_dispose(scope : Int32) -> Int32 {
  driver.nb_rt_scope_dispose(scope)
}

///|
#export_name("nb_rt_set_style")
pub fn nb_rt_set_style(node : Int32, style_id : Int32) -> Int32 {
  driver.nb_rt_set_style(node, style_id)
}

///|
#export_name("nb_rt_set_text")
pub fn nb_rt_set_text(node : Int32, text : String) -> Int32 {
  driver.nb_rt_set_text(node, text)
}

///|
#export_name("nb_rt_set_visible")
pub fn nb_rt_set_visible(node : Int32, visible : Int32) -> Int32 {
  driver.nb_rt_set_visible(node, visible)
}

///|
#export_name("nb_rt_submit_form")
pub fn nb_rt_submit_form(form : Int32) -> Int32 {
  driver.nb_rt_submit_form(form)
}

///|
#export_name("nb_rt_vlist_set_rows_json")
pub fn nb_rt_vlist_set_rows_json(list : Int32, rows_json : String) -> Int32 {
  driver.nb_rt_vlist_set_rows_json(list, rows_json)
}

///|
#export_name("nb_rt_vlist_set_selected")
pub fn nb_rt_vlist_set_selected(list : Int32, row_key : String) -> Int32 {
  driver.nb_rt_vlist_set_selected(list, row_key)
}

///|
#export_name("nb_rt_vlist_set_synthetic_count")
pub fn nb_rt_vlist_set_synthetic_count(list : Int32, count : Int32) -> Int32 {
  let rc = driver.nb_rt_vlist_set_synthetic_count(list, count)
  if rc == 0 && list == ctl.list_handle() {
    pending_stress.val = Some(count > 0)
  }
  rc
}

// -- the two `connectHttpGroup` pools ---------------------------------------------

///|
fn http_pool(bridge : Bool) -> @ob_web.WebPool? {
  guard pools.val is Some((b, l)) else { return None }
  Some(if bridge { b } else { l })
}

///|
fn request_int(bridge : Bool, index : Int32) -> Int32 {
  guard http_pool(bridge) is Some(p) else { return 0 }
  if index == -1 {
    p.request_count()
  } else {
    p.request_ticket(index)
  }
}

///|
fn request_text(bridge : Bool, request : Int32, field : Int32) -> String {
  guard http_pool(bridge) is Some(p) else { return "" }
  match field {
    0 => p.request_method(request)
    1 => p.request_url(request)
    2 => p.request_headers(request)
    _ => p.request_body(request)
  }
}

///|
fn receive_http(
  bridge : Bool,
  ticket : Int32,
  status : Int32,
  ms : Int32,
  body : String,
) -> Int32 {
  guard http_pool(bridge) is Some(p) else { return 0 }
  p.receive(ticket, status, elapsed_ms=ms, body~).to_int()
}

///|
#export_name("td_b_request_count")
pub fn td_b_request_count() -> Int32 {
  request_int(true, -1)
}

///|
#export_name("td_b_request_ticket")
pub fn td_b_request_ticket(i : Int32) -> Int32 {
  if i < 0 {
    0
  } else {
    request_int(true, i)
  }
}

///|
#export_name("td_b_request_method")
pub fn td_b_request_method(i : Int32) -> String {
  request_text(true, i, 0)
}

///|
#export_name("td_b_request_url")
pub fn td_b_request_url(i : Int32) -> String {
  request_text(true, i, 1)
}

///|
#export_name("td_b_request_headers")
pub fn td_b_request_headers(i : Int32) -> String {
  request_text(true, i, 2)
}

///|
#export_name("td_b_request_body")
pub fn td_b_request_body(i : Int32) -> String {
  request_text(true, i, 3)
}

///|
#export_name("td_b_receive")
pub fn td_b_receive(
  ticket : Int32,
  status : Int32,
  ms : Int32,
  body : String,
) -> Int32 {
  receive_http(true, ticket, status, ms, body)
}

///|
#export_name("td_l_request_count")
pub fn td_l_request_count() -> Int32 {
  request_int(false, -1)
}

///|
#export_name("td_l_request_ticket")
pub fn td_l_request_ticket(i : Int32) -> Int32 {
  if i < 0 {
    0
  } else {
    request_int(false, i)
  }
}

///|
#export_name("td_l_request_method")
pub fn td_l_request_method(i : Int32) -> String {
  request_text(false, i, 0)
}

///|
#export_name("td_l_request_url")
pub fn td_l_request_url(i : Int32) -> String {
  request_text(false, i, 1)
}

///|
#export_name("td_l_request_headers")
pub fn td_l_request_headers(i : Int32) -> String {
  request_text(false, i, 2)
}

///|
#export_name("td_l_request_body")
pub fn td_l_request_body(i : Int32) -> String {
  request_text(false, i, 3)
}

///|
#export_name("td_l_receive")
pub fn td_l_receive(
  ticket : Int32,
  status : Int32,
  ms : Int32,
  body : String,
) -> Int32 {
  receive_http(false, ticket, status, ms, body)
}
