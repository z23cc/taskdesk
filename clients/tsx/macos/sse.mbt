// The live link: NativeBit's `SseClient` on the server's `/events`, with the
// resume cursor, the reconnect ladder and the auth stop the Web host's
// `nb_fetch_sse.mjs` also follows. It only ever asks the controller for a
// fresh list; it never writes a draft.

///|
fn sse_backoff_ms(attempt : Int32) -> UInt64 {
  match attempt {
    0 => 250UL
    1 => 500UL
    2 => 1_000UL
    3 => 2_000UL
    _ => 5_000UL
  }
}

///|
priv enum LinkPhase {
  Connecting
  Live
  Waiting(UInt64)
  Revoked
}

///|
struct SseLink {
  client : @mac_http.SseClient
  url : String
  token : String
  mut phase : LinkPhase
  mut attempt : Int32
  /// `SseClient::connect` clears the client's own cursor, so the resume point
  /// is kept here and read before every reconnect.
  mut resume_id : String?
  mut observed_id : String?
}

///|
fn SseLink::new(base_url : String, token : String) -> SseLink {
  {
    client: @mac_http.SseClient::new(),
    url: base_url + "/events",
    token,
    phase: Connecting,
    attempt: 0,
    resume_id: None,
    observed_id: None,
  }
}

///|
fn SseLink::open(self : SseLink) -> Unit {
  let headers = [("Authorization", "Bearer " + self.token)]
  self.observed_id = None
  match self.resume_id {
    Some(id) => self.client.connect(url=self.url, headers~, last_event_id=id)
    None => self.client.connect(url=self.url, headers~)
  }
  self.phase = Connecting
}

///|
fn SseLink::is_live(self : SseLink) -> Bool {
  self.phase is Live
}

///|
/// The link state the banner shows.
fn SseLink::label(self : SseLink) -> String {
  match self.phase {
    Connecting => "connecting"
    Live => "live"
    Waiting(_) => "retrying"
    Revoked => "revoked"
  }
}

///|
/// Whether the link still needs ticks: everything but a revoked stream.
fn SseLink::wants_tick(self : SseLink) -> Bool {
  !(self.phase is Revoked)
}

///|
fn SseLink::dispose(self : SseLink) -> Unit {
  self.client.dispose()
}

///|
/// Drains the stream into `ctl`, then advances the connection.
fn SseLink::tick(
  self : SseLink,
  ctl : @shared.SliceController,
  now_ms : UInt64,
  trace~ : Bool = false,
) -> Unit {
  // Frames already delivered are read before any reconnect could drop them.
  let frames = self.client.poll()
  let observed = self.client.last_event_id()
  if observed != self.observed_id {
    self.observed_id = observed
    match observed {
      Some("") => self.resume_id = None
      Some(id) => self.resume_id = Some(id)
      None => ()
    }
  }
  for frame in frames {
    match frame.event {
      Some("changed") => {
        let id = frame.id.unwrap_or("")
        ctl.on_change_event(id)
        if trace &&
          @transport.parse_body(frame.data) is Parsed(Object(fields)) &&
          fields.get("actor") is Some(String(actor)) {
          smoke_marker("SSE_CHANGED seq=\{id} by \{actor}")
        }
      }
      // A gap the stream cannot replay: the whole list is read again.
      Some("resync") => {
        self.resume_id = None
        ctl.on_change_event(frame.id.unwrap_or("resync"))
      }
      _ => ()
    }
  }
  if self.client.take_overflowed() {
    self.resume_id = None
    ctl.on_change_event("overflow")
  }
  match (self.phase, self.client.state()) {
    (Revoked, _) => ()
    (Waiting(due), _) => if now_ms >= due { self.open() }
    (_, Open) =>
      if !(self.phase is Live) {
        self.phase = Live
        self.attempt = 0
      }
    (_, Connecting) => self.phase = Connecting
    (_, Idle) => self.open()
    (_, Closed(reason)) =>
      if reason == "HTTP 401" || reason == "HTTP 403" {
        self.phase = Revoked
      } else {
        let delay = sse_backoff_ms(self.attempt)
        self.attempt += 1
        self.phase = Waiting(now_ms + delay)
      }
  }
  ctl.on_link(self.label())
}
