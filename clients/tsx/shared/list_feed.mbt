// The `tasks_list` feed of the left pane.
//
// It owns its own `HttpTransport`: a transport treats any ticket missing from
// the snapshot it is polled with as cancelled, so it can never be shared with
// the bridge's driver. Requests coalesce: any number of change events while a
// read is on the wire cost exactly one more read after it lands.

///|
pub(all) enum ListReadOutcome {
  Waiting
  Loaded
  Failed
  AccessRevoked
}

///|
pub struct TaskListFeed {
  priv route : @transport.OpRoute
  priv credentials : @transport.Credentials
  priv mut wanted : Bool
  priv mut ticket : Int32
  priv mut in_flight : (Int32, @transport.OpHttpRequest)?
  priv mut not_before_ms : UInt64
  priv mut failures : Int32
  priv mut rows : Array[TaskRow]
  priv mut loads : Int32
  priv mut last_error : String
}

///|
pub fn TaskListFeed::new(credentials~ : @transport.Credentials) -> TaskListFeed {
  {
    route: @transport.OpRoute::of_spec(@td_spec.tasks_list_spec()).unwrap(),
    credentials,
    wanted: false,
    ticket: 0,
    in_flight: None,
    not_before_ms: 0UL,
    failures: 0,
    rows: [],
    loads: 0,
    last_error: "",
  }
}

///|
/// Asks for a fresh list; coalesced with any read already wanted.
pub fn TaskListFeed::request(self : TaskListFeed) -> Unit {
  self.wanted = true
}

///|
/// The rows of the last successful read.
pub fn TaskListFeed::rows(self : TaskListFeed) -> Array[TaskRow] {
  self.rows
}

///|
/// How many reads have landed.
pub fn TaskListFeed::loads(self : TaskListFeed) -> Int32 {
  self.loads
}

///|
pub fn TaskListFeed::last_error(self : TaskListFeed) -> String {
  self.last_error
}

///|
/// Whether a read is owed and may start at `now_ms`.
pub fn TaskListFeed::ready_to_send(
  self : TaskListFeed,
  now_ms : UInt64,
) -> Bool {
  self.in_flight is None && self.wanted && now_ms >= self.not_before_ms
}

///|
/// Milliseconds until an owed read waiting out its retry delay may start,
/// `None` when none is waiting.
pub fn TaskListFeed::next_retry_in_ms(
  self : TaskListFeed,
  now_ms : UInt64,
) -> UInt64? {
  if self.in_flight is None && self.wanted && now_ms < self.not_before_ms {
    Some(self.not_before_ms - now_ms)
  } else {
    None
  }
}

///|
/// Whether a read is on the wire or owed.
pub fn TaskListFeed::active(self : TaskListFeed) -> Bool {
  self.wanted || self.in_flight is Some(_)
}

///|
pub fn TaskListFeed::find(self : TaskListFeed, id : String) -> TaskRow? {
  for row in self.rows {
    if row.id == id {
      return Some(row)
    }
  }
  None
}

///|
fn retry_delay_ms(failures : Int32) -> UInt64 {
  match failures {
    0 | 1 => 250UL
    2 => 500UL
    3 => 1_000UL
    _ => 2_000UL
  }
}

///|
/// Starts an owed read and reports the outcome of a completion.
pub fn TaskListFeed::pump(
  self : TaskListFeed,
  transport : &@transport.HttpTransport,
  now_ms : UInt64,
) -> ListReadOutcome {
  if self.in_flight is None && self.wanted && now_ms >= self.not_before_ms {
    match self.route.project(Json::object(Map([]))) {
      Ok(request) => {
        self.ticket = self.ticket + 1
        self.in_flight = Some(
          (self.ticket, request.with_credentials(self.credentials)),
        )
        self.wanted = false
      }
      Err(_) => {
        self.wanted = false
        self.last_error = "tasks_list does not project"
        return Failed
      }
    }
  }
  guard self.in_flight is Some(job) else { return Waiting }
  guard transport.poll([job]) is Some((ticket, result)) && ticket == job.0 else {
    return Waiting
  }
  self.in_flight = None
  let failed = (reason : String) => {
    self.failures = self.failures + 1
    self.last_error = reason
    self.wanted = true
    self.not_before_ms = now_ms + retry_delay_ms(self.failures)
    Failed
  }
  match result {
    Ok({ status: 200, body, }) =>
      match @transport.parse_body(body) {
        Parsed(json) => {
          self.rows = parse_task_list(json)
          self.loads = self.loads + 1
          self.failures = 0
          self.last_error = ""
          Loaded
        }
        _ => failed("tasks_list reply is not JSON")
      }
    // Retrying a refused credential only repeats the refusal. A later change
    // event or reconnect asks again.
    Ok({ status: 401 | 403 as status, .. }) => {
      self.failures = self.failures + 1
      self.last_error = "tasks_list HTTP " + status.to_string()
      self.wanted = false
      AccessRevoked
    }
    Ok({ status, .. }) => failed("tasks_list HTTP " + status.to_string())
    Err(error) => failed(error.reason())
  }
}
