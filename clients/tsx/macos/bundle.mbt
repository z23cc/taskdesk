// The desktop `BundlePort`: `QuickJsBundle` with every lifecycle call passed
// through unchanged, plus the one observation the controller needs.
//
// `QuickJsBundle` binds `nb_rt_*` straight to `RuntimeHost`, so the host
// cannot see which row script selected or when it switched the list to stress
// mode. Both are discrete user actions the host already resolved and is now
// dispatching, so they are read here, on their way into script, and handed to
// the controller once script accepted them.

///|
struct Dispatch {
  action : String
  payload : String
  /// Script entries the dispatch itself cost.
  entries : Int64
  rc : Int32
}

///|
struct ObservedBundle {
  inner : @quickjs.QuickJsBundle
  mut ctl : @shared.SliceController?
  log : Array[Dispatch]
}

///|
fn ObservedBundle::new(inner : @quickjs.QuickJsBundle) -> ObservedBundle {
  { inner, ctl: None, log: [], }
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn load(self, meta) {
  @runtime_abi.BundlePort::load(self.inner, meta)
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn mount(self, scope, node) {
  @runtime_abi.BundlePort::mount(self.inner, scope, node)
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn dispatch(
  self,
  action,
  payload,
  gen,
) {
  let before = self.inner.js_entries()
  let rc = @runtime_abi.BundlePort::dispatch(self.inner, action, payload, gen)
  self.log.push({
    action,
    payload,
    entries: self.inner.js_entries() - before,
    rc,
  })
  if rc == 0 && self.ctl is Some(ctl) {
    match action {
      "select_task" => ctl.on_selected(payload)
      "toggle_stress" => ctl.on_stress(!ctl.stress())
      "open_palette" => ctl.forms().reset_palette_query()
      _ => ctl.on_shell_action(action)
    }
  }
  rc
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn flush(self) {
  @runtime_abi.BundlePort::flush(self.inner)
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn drain(self, budget_ms) {
  @runtime_abi.BundlePort::drain(self.inner, budget_ms)
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn dispose(self, scope) {
  @runtime_abi.BundlePort::dispose(self.inner, scope)
}

///|
impl @runtime_abi.BundlePort for ObservedBundle with fn close(self) {
  @runtime_abi.BundlePort::close(self.inner)
}
