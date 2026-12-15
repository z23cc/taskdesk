///|
/// In-process commit notifier shared by every SSE subscriber.
///
/// `version` is bumped once per committed write transaction so a subscriber can
/// tell "nothing happened since I last looked" from "a write landed while I was
/// querying". The condition variable only removes polling latency for writes made
/// by *this* process; writes from a separate `--stdio` MCP process are invisible
/// here and are caught by the subscriber's periodic `change_log` probe instead.
pub struct EventHub {
  priv cond : @cond_var.Cond
  priv mut version : Int64
}

///|
pub fn EventHub::new() -> EventHub {
  { cond: @cond_var.Cond(), version: 0L, }
}

///|
/// Current commit counter. Read it *before* querying `change_log` so a commit
/// racing the query is observed as a version change rather than lost.
pub fn EventHub::version(self : EventHub) -> Int64 {
  self.version
}

///|
/// Called after a write transaction has actually committed.
pub fn EventHub::notify(self : EventHub) -> Unit {
  self.version += 1L
  self.cond.broadcast()
}

///|
/// Block until either a local commit arrives or `timeout_ms` elapses. Returns
/// immediately when `seen` is already stale, which closes the window between a
/// subscriber's last query and this wait.
pub async fn EventHub::wait_for_change(
  self : EventHub,
  seen : Int64,
  timeout_ms~ : Int32,
) -> Unit {
  if self.version != seen {
    return
  }
  ignore(@async.with_timeout_opt(timeout_ms, () => self.cond.wait()))
}
