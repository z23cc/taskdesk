// The live-change link: a thin, testable state machine over NativeBit's
// `SseClient`.
//
// It never writes a draft. Its whole job is to decide *when* the window should
// ask the driver for a fresh `tasks_list`, and what the status badge says. Every
// refresh then runs through the ordinary `ResourceCache` -> `ResourceRefresh`
// path, which is what keeps a dirty or composing draft from being overwritten.

///|
/// Reconnect ladder for a stream that dropped for any reason other than an
/// authentication refusal.
fn sse_backoff_ms(attempt : Int32) -> UInt64 {
  match attempt {
    0 => 500UL
    1 => 1_000UL
    2 => 2_000UL
    _ => 5_000UL
  }
}

///|
/// Only an authentication refusal stops the ladder.
///
/// Everything else `SseClient` can report -- `EOF`, `Idle timeout`,
/// `Unexpected Content-Type`, a libcurl message -- is a transport hiccup that a
/// reconnect can fix. Treating any of those as terminal would leave the window
/// silently stale until the user restarted it.
fn sse_is_auth_revoked(reason : String) -> Bool {
  reason == "HTTP 401" || reason == "HTTP 403"
}

///|
#derive(Eq, Debug)
enum SsePhase {
  Cold
  Connecting
  Live
  Waiting(UInt64)
  Revoked
}

///|
/// What one tick of the link asks the window to do.
struct SseOutcome {
  mut refresh_list : Bool
  /// Set when the cursor can no longer be trusted (`resync`, or a dropped
  /// event): the next connect must start without one.
  mut full_reload : Bool
  mut redraw : Bool
  mut last_change : String
}

///|
fn SseOutcome::new() -> SseOutcome {
  { refresh_list: false, full_reload: false, redraw: false, last_change: "", }
}

///|
struct SseLink {
  client : @mac_http.SseClient
  url : String
  token : String
  mut phase : SsePhase
  mut attempt : Int32
  /// Our own copy of the resume point. `SseClient::connect` clears the client's
  /// `last_event_id()` on every call, so resuming has to be explicit and the id
  /// has to be read *before* reconnecting.
  mut resume_id : String?
  /// True once a gap is known. The next connect then carries no cursor at all,
  /// because resuming from a stale id would silently skip the missed writes.
  mut distrust_cursor : Bool
  /// The last value `client.last_event_id()` was *seen* holding.
  ///
  /// The client's cursor persists across ticks, so re-reading it every tick and
  /// assigning it would keep overwriting `resume_id` with the same stale id --
  /// including over a restart point a `resync` frame had just supplied in its
  /// `data`. Only a change is news.
  mut observed_event_id : String?
  mut last_seq : String
  mut note : String
}

///|
fn SseLink::new(base_url : String, token : String) -> SseLink {
  {
    client: @mac_http.SseClient::new(),
    // Normalized again rather than trusted: a trailing slash here would make
    // every connect ask for `//events`, which the server 404s, and a 404 is not
    // an auth refusal -- so the link would reconnect on the ladder forever
    // while the badge claimed it was merely reconnecting.
    url: normalize_base_url(base_url) + "/events",
    token,
    phase: Cold,
    attempt: 0,
    resume_id: None,
    distrust_cursor: false,
    observed_event_id: None,
    last_seq: "",
    note: "connecting",
  }
}

///|
/// The badge the top bar shows.
fn SseLink::badge(self : SseLink) -> String {
  match self.phase {
    Live => if self.last_seq == "" { "Live" } else { "Live #\{self.last_seq}" }
    Connecting | Cold => "Connecting"
    Waiting(_) => "Reconnecting"
    Revoked => "Auth Revoked"
  }
}

///|
/// Whether the window still has to be woken for this link. False only once the
/// link is terminally revoked, so a pending reconnect timer always gets its tick.
fn SseLink::wants_tick(self : SseLink) -> Bool {
  !(self.phase is Revoked)
}

///|
/// Open the stream. Always called straight after the queue has been drained and
/// its events handled, so no tail frame is thrown away.
fn SseLink::open(self : SseLink) -> Unit {
  let cursor = if self.distrust_cursor { None } else { self.resume_id }
  self.distrust_cursor = false
  // `connect` clears the client's own `last_event_id()`. Forgetting what we last
  // saw it holding keeps that clear from reading as a change on the next tick,
  // which would wipe the resume point we are connecting with right now.
  self.observed_event_id = None
  match cursor {
    Some(id) =>
      self.client.connect(
        url=self.url,
        headers=[("Authorization", "Bearer " + self.token)],
        last_event_id=id,
      )
    None =>
      self.client.connect(url=self.url, headers=[
        ("Authorization", "Bearer " + self.token),
      ])
  }
  self.phase = Connecting
}

///|
fn SseLink::dispose(self : SseLink) -> Unit {
  self.client.dispose()
}

///|
/// Parse a frame's `data:` payload, or nothing when it is not JSON.
fn parse_json_or_none(text : String) -> @json.Json? {
  Some(@json.parse(text)) catch {
    _ => None
  }
}

///|
/// Pull the `seq` out of a `changed` or `resync` frame.
fn sse_event_seq(data : String) -> String? {
  guard parse_json_or_none(data) is Some(Object(fields)) else { return None }
  match fields.get("seq") {
    Some(Number(n, ..)) => Some(n.to_int64().to_string())
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
/// A one-line summary of a `changed` frame, for the status bar.
fn sse_change_summary(data : String) -> String {
  guard parse_json_or_none(data) is Some(Object(fields)) else {
    return "remote change"
  }
  let actor = match fields.get("actor") {
    Some(String(s)) => s
    _ => "?"
  }
  let kind = match fields.get("kind") {
    Some(String(s)) => s
    _ => "changed"
  }
  let task = match fields.get("task_id") {
    Some(String(s)) => s
    _ => "?"
  }
  let revision = match fields.get("revision") {
    Some(Number(n, ..)) => n.to_int().to_string()
    _ => "?"
  }
  "\{kind} \{task} -> r\{revision} by \{actor}"
}

///|
fn SseLink::absorb(
  self : SseLink,
  name : String?,
  data : String,
  out : SseOutcome,
) -> Unit {
  match name {
    Some("changed") => {
      if sse_event_seq(data) is Some(seq) {
        self.last_seq = seq
      }
      out.refresh_list = true
      out.redraw = true
      out.last_change = sse_change_summary(data)
      self.note = out.last_change
    }
    Some("resync") => {
      // The server says our cursor is unusable or too far behind. The id it
      // carries is a valid restart point, but the gap before it is not
      // recoverable from the stream, so the list is reloaded in full.
      if sse_event_seq(data) is Some(seq) {
        self.last_seq = seq
        self.resume_id = Some(seq)
      } else {
        self.distrust_cursor = true
      }
      out.refresh_list = true
      out.full_reload = true
      out.redraw = true
      self.note = "resync: reloading the full task list"
    }
    Some("unavailable") => {
      // No `id:` on this frame, so the cursor we already hold stays valid.
      self.note = "server store unavailable; retrying"
      out.redraw = true
    }
    _ => ()
  }
}

///|
/// Adopt the stream's own cursor, but only when it actually moved.
///
/// The client's `last_event_id()` is the authority on where the stream stands: a
/// frame carrying only an `id:` advances it without ever being delivered, so
/// tracking ids off delivered frames alone would resume from a point the stream
/// has already passed. It is also *persistent*, which is the trap -- assigning
/// it every tick would keep re-applying one stale id, overwriting a restart
/// point a `resync` had supplied in its `data` on the tick before.
///
/// An empty id is the server explicitly clearing the cursor, which is not the
/// same as having no opinion, so it drops the resume point rather than being
/// skipped over.
///
/// Returns true when a genuinely new id was adopted.
fn SseLink::adopt_cursor(self : SseLink, observed : String?) -> Bool {
  guard observed != self.observed_event_id else { return false }
  self.observed_event_id = observed
  match observed {
    Some("") => {
      self.resume_id = None
      false
    }
    Some(id) => {
      self.resume_id = Some(id)
      // A fresh id on a live stream is a restart point taken *after* whatever
      // reload an earlier gap forced, so the gap stops being a reason to throw
      // the cursor away. Without this an overflow cost a full reload on every
      // reconnect for the rest of the session.
      if self.phase is Live {
        self.distrust_cursor = false
      }
      true
    }
    // `connect` cleared it; our own resume point is what the reconnect carries.
    None => false
  }
}

///|
/// Drain the queue, fold every frame into the link, then advance the connection
/// state machine. Called from the window source and from the smoke run's own
/// loop, so both exercise the same code.
fn SseLink::tick(self : SseLink, now_ms : UInt64) -> SseOutcome {
  let out = SseOutcome::new()

  // Drained first, unconditionally: a stream that has already closed may still
  // have delivered frames waiting, and reconnecting before reading them would
  // lose the very writes the reconnect is meant to catch up on.
  let frames = self.client.poll()

  // Read before the frames are folded in, so a `resync` -- which carries its
  // restart point in `data` and no `id:` at all -- still has the last word.
  ignore(self.adopt_cursor(self.client.last_event_id()))
  for event in frames {
    self.absorb(event.event, event.data, out)
  }

  // A dropped event is a gap exactly like a `resync`, and the resume point can
  // no longer be trusted because it only tracks frames that were delivered.
  if self.client.take_overflowed() {
    self.distrust_cursor = true
    out.refresh_list = true
    out.full_reload = true
    out.redraw = true
    self.note = "event queue overflowed; reloading the full task list"
  }
  match (self.phase, self.client.state()) {
    (Revoked, _) => ()
    (Waiting(due), _) =>
      if now_ms >= due {
        self.open()
        out.redraw = true
      }
    (_, Open) => {
      if !(self.phase is Live) {
        // A reconnect can only resume from the cursor it holds; a write that
        // landed inside the reconnect window is picked up by this refresh.
        self.phase = Live
        self.attempt = 0
        self.note = "live"
        out.refresh_list = true
        out.redraw = true
      }
      ()
    }
    (_, Connecting) =>
      if !(self.phase is Connecting) {
        self.phase = Connecting
        out.redraw = true
      }
    (_, Idle) => {
      self.open()
      out.redraw = true
    }
    (_, Closed(reason)) =>
      if sse_is_auth_revoked(reason) {
        self.phase = Revoked
        self.note = "authentication refused (\{reason}); stream stopped"
        out.redraw = true
      } else {
        let delay = sse_backoff_ms(self.attempt)
        self.attempt += 1
        self.phase = Waiting(now_ms + delay)
        self.note = "stream closed (\{reason}); reconnecting in \{delay}ms"
        out.redraw = true
      }
  }
  out
}
