// `--smoke`: the same application code, driven without a window.
//
// Every step runs through the real controls, the real `BindingDriver`, the real
// `ClientPool` and the real `SseClient`; nothing is stubbed. The run prints one
// marker line per milestone, which `scripts/verify_desktop_e2e.py` reads to know
// when to drive the independent `--stdio` agent, cut a response, or restart the
// server. Where the desktop can observe a condition itself it waits on that
// instead, so there is exactly one synchronisation channel per direction.

///|
/// A committed edit of `text` with the caret at the end and no marked range:
/// what the host hands a text input after a keystroke.
fn typed_text(text : String) -> @engine.TextEditState {
  {
    text,
    anchor: text.length(),
    focus: text.length(),
    goal_x_pt: 0.0,
    affinity: Downstream,
    marked_start: 0,
    marked_len: 0,
    marked_clauses: [],
  }
}

///|
struct SmokeRig {
  state : DeskState
  /// A second pool for the drop proxy's admin endpoints. Keeping it off the
  /// driver's pool means an admin call can never be mistaken for an operation.
  admin : @ob_macos.ClientPool
  mut ticket : Int32
}

///|
fn SmokeRig::say(self : SmokeRig, line : String) -> Unit {
  self.state.mark(line)
}

///|
/// Advance the whole application one round. Identical to what the window source
/// does on every host wake.
fn SmokeRig::pump(self : SmokeRig) -> Unit {
  ignore(self.state.tick(now_ms()))
}

///|
fn SmokeRig::wait(
  self : SmokeRig,
  label : String,
  timeout_ms : UInt64,
  predicate : () -> Bool,
) -> Unit raise {
  let deadline = now_ms() + timeout_ms
  while now_ms() < deadline {
    self.pump()
    if predicate() {
      return
    }
  }
  fail("timed out waiting for \{label} (status: \{self.state.status_line})")
}

///|
/// One blocking request to the proxy's admin surface. Returns the HTTP status,
/// or 0 when the connection failed, which is what an upstream that is not
/// listening looks like from here.
fn SmokeRig::admin_call(
  self : SmokeRig,
  verb : @spec.HttpMethod,
  path : String,
  timeout_ms~ : UInt64 = 10_000UL,
) -> Int32 raise {
  self.ticket += 1
  let ticket = self.ticket
  let request = @ob.OpHttpRequest::new(verb~, path~)
  let deadline = now_ms() + timeout_ms
  while now_ms() < deadline {
    // The application keeps running while an admin call is outstanding, so the
    // SSE link still reconnects during a server restart.
    self.pump()
    match @ob.HttpTransport::poll(self.admin, [(ticket, request)]) {
      Some((_, Ok(reply))) => return reply.status
      Some((_, Err(_))) => return 0
      None => ()
    }
  }
  fail("admin call \{path} did not complete")
}

// -- control drivers ---------------------------------------------------------

///|
fn SmokeRig::type_into(
  self : SmokeRig,
  create : Bool,
  pointer : String,
  text : String,
) -> Unit {
  self.state.apply_field_event(
    create,
    Text(pointer~, event=Edit(typed_text(text))),
  )
}

///|
fn SmokeRig::toggle(
  self : SmokeRig,
  create : Bool,
  pointer : String,
  value : Bool,
) -> Unit {
  self.state.apply_field_event(create, Toggle(pointer~, value~))
}

///|
/// Drive a Select the way a mouse does: pick the option whose key the view
/// itself published for that value.
fn SmokeRig::choose(
  self : SmokeRig,
  create : Bool,
  pointer : String,
  value : String,
) -> Unit {
  let form_id = if create {
    self.state.create_form_id
  } else {
    self.state.edit_form_id
  }
  let key = @ob.option_key(form_instance_id=form_id, pointer~, value~)
  self.state.apply_field_event(create, Choose(pointer~, action=Pick(key)))
}

///|
fn SmokeRig::write_audit(self : SmokeRig, create : Bool, text : String) -> Unit {
  let event : @base.TextInputEvent = Edit(typed_text(text))
  if create {
    ignore(desk_update(self.state, CreateAudit(event)))
  } else {
    ignore(desk_update(self.state, EditAudit(event)))
  }
}

///|
fn SmokeRig::draft_of(self : SmokeRig, create : Bool) -> @ob.DraftState raise {
  let form_id = if create {
    self.state.create_form_id
  } else {
    self.state.edit_form_id
  }
  guard self.state.driver.draft(form_id) is Some(draft) else {
    fail("no open draft for form \{form_id}")
  }
  draft
}

///|
fn SmokeRig::selected(self : SmokeRig) -> TaskSummary raise {
  guard find_task(self.state.tasks, self.state.selected_id) is Some(task) else {
    fail("no task is selected")
  }
  task
}

// -- NBAX v5 ------------------------------------------------------------------

///|
/// Render one real frame with accessibility capture on and prove the server's
/// cross-field refusal reached the accessibility tree attached to the field it
/// names, rather than only the status line.
fn SmokeRig::assert_ax_invalid(
  self : SmokeRig,
  pointer : String,
  errors : @ob.FieldErrors,
) -> Unit raise {
  guard errors.for_pointer(pointer) is Some(message) else {
    fail("no field error is attached to \{pointer}")
  }
  let app : @element.App[DeskState, DeskMsg] = {
    update: desk_update,
    view: desk_view,
    on_host: _ => None,
  }
  let runtime = @element.Runtime::new(app, self.state, 1120.0, 720.0, 1.0)
  runtime.set_ax_capture(true)
  runtime.set_shell_caps(@element.shell_cap_nbax_v5)
  let shaper = @engine.DeterministicMetricsShaper::new()
  ignore(runtime.frame([], 1UL, shaper, _ => Accepted))
  guard runtime.capture_ax_snapshot() is Some(snapshot) else {
    fail("NBAX v5 published no snapshot")
  }
  let invalid = runtime.ax_invalid_ids(snapshot)
  let error_nodes = snapshot.nodes.filter(node => node.role is ErrorMessage)
  if invalid.is_empty() {
    fail("no control carries the NBAX v5 invalid bit")
  }
  if error_nodes.is_empty() {
    fail("NBAX v5 published no ErrorMessage node")
  }
  // Ties the published node to this pointer by the message the server wrote,
  // which is stronger than counting nodes: a stray error elsewhere would not
  // carry this text.
  let matched = error_nodes.filter(node => {
    node.label.contains(message) || node.value.contains(message)
  })
  if matched.is_empty() {
    fail(
      "no ErrorMessage node carries the \{pointer} message (\{error_nodes.length()} error node(s) present)",
    )
  }
  self.say(
    "NBAX_OK pointer=\{pointer} invalid=\{invalid.length()} error_nodes=\{error_nodes.length()}",
  )
}

// -- the run -------------------------------------------------------------------

///|
/// Steps 4 to 6: everything that needs a second OS process writing the same
/// database and a proxy willing to lose one reply. Split out so a bare
/// `--smoke` can run the rest of the suite without them.
fn SmokeRig::cross_process_checks(
  self : SmokeRig,
  created : TaskSummary,
) -> Unit raise {
  // (4) An independent `--stdio` process writes the same database. The dirty
  // draft below must survive the refresh that the change stream triggers.
  ignore(desk_update(self.state, SelectTask(created.id)))
  self.type_into(false, "/title", "人类草稿 Human draft")
  let dirty_base = self.draft_of(false).base_revision
  if !self.draft_of(false).dirty {
    fail("the edit draft is not dirty after typing")
  }
  let seq_before = self.state.sse.last_seq
  self.say("AWAIT_STDIO task=\{created.id} rev=\{created.revision}")
  self.wait("a changed event from the independent STDIO agent", 20_000UL, () => {
    find_task(self.state.tasks, created.id) is Some(task) &&
    task.updated_by == "agent-stdio" &&
    self.state.sse.last_seq != seq_before
  })
  guard self.draft_of(false).base_revision == dirty_base else {
    fail("the remote write moved a dirty draft's baseline")
  }
  if self.draft_of(false).field("/title") is Some(RawText(title)) {
    if title != "人类草稿 Human draft" {
      fail("the remote refresh overwrote the dirty title with \{title}")
    }
  } else {
    fail("the dirty title is gone")
  }
  guard find_task(self.state.tasks, created.id) is Some(remote) else {
    fail("the remotely changed task left the list")
  }
  self.say(
    "STDIO_SEEN rev=\{remote.revision} actor=\{remote.updated_by} seq=\{self.state.sse.last_seq}",
  )

  // (5) Submitting that stale draft hits a real 409, which pulls the full
  // multi-field snapshot before the user chooses.
  ignore(desk_update(self.state, SubmitEdit))
  self.wait("the 409 conflict snapshot", 15_000UL, () => {
    self.state.driver.draft(self.state.edit_form_id) is Some(draft) &&
    draft.pending_conflict() is Some(conflict) &&
    conflict.server_snapshot.revision is Some(_) &&
    conflict.server_snapshot.pointers().length() >= 4
  })
  guard self.draft_of(false).pending_conflict() is Some(conflict) else {
    fail("the conflict vanished")
  }
  for pointer in editable_pointers() {
    if conflict.server_snapshot.field(pointer) is None {
      fail("the conflict snapshot is missing \{pointer}")
    }
  }
  self.say(
    "CONFLICT_SNAPSHOT rev=\{conflict.server_snapshot.revision.unwrap_or("?")} fields=\{conflict.server_snapshot.pointers().length()}",
  )
  ignore(desk_update(self.state, ConflictKeep))
  ignore(desk_update(self.state, SubmitEdit))
  self.wait("the rebased write to commit", 15_000UL, () => {
    find_task(self.state.tasks, created.id) is Some(task) &&
    task.title == "人类草稿 Human draft" &&
    task.revision > remote.revision
  })
  guard find_task(self.state.tasks, created.id) is Some(rebased) else {
    fail("the rebased task left the list")
  }
  self.say("CONFLICT_RESOLVED rev=\{rebased.revision} title=\{rebased.title}")

  // (6) A write that lands but whose response is cut, then a server restart,
  // then a replay under the frozen key.
  self.type_into(false, "/title", "丢响应重放 Replay")
  let armed = self.admin_call(Post, "/__drop_next")
  if armed != 200 {
    fail("the drop proxy refused to arm (HTTP \{armed})")
  }
  self.say("ARMED_DROP")
  ignore(desk_update(self.state, SubmitEdit))
  self.wait("the lost response to freeze the intent", 30_000UL, () => {
    self.state.frozen_intent() is Some(_)
  })
  guard self.state.frozen is Some(frozen_record) else { fail("nothing froze") }
  let frozen_id = frozen_record.intent_id
  let frozen_key = frozen_record.key
  self.say(
    "AWAIT_RESTART intent=\{frozen_id} key=\{frozen_key} task=\{created.id}",
  )
  // The gate is closed by `/__drop_next` and only the harness reopens it, once
  // the server has been killed, restarted and written to by another subject.
  //
  // Polled every 250 ms rather than as fast as the loop will go: each call is
  // its own TCP connection, and a hot loop would burn through the ephemeral
  // port range in seconds and take the SSE reconnect down with it.
  let mut gate = 0
  let gate_deadline = now_ms() + 180_000UL
  let mut next_poll = now_ms()
  while gate != 200 && now_ms() < gate_deadline {
    if now_ms() >= next_poll {
      gate = self.admin_call(Get, "/__gate", timeout_ms=15_000UL)
      next_poll = now_ms() + 250UL
    } else {
      self.pump()
    }
  }
  if gate != 200 {
    fail("the harness never reopened the drop proxy's gate")
  }
  self.say("GATE_OPEN")
  // The SSE link dropped when the server was killed and has to climb its own
  // backoff ladder back to Open against the restarted process.
  self.wait("the change stream to reconnect after the restart", 60_000UL, () => {
    self.state.sse.phase is Live
  })
  ignore(desk_update(self.state, RefreshList))
  // The lost write itself committed, and its `changed` frame reached the list
  // before the kill, so "the revision moved" is already true here. What proves
  // the restart is the *other* subject's write landing on top of it.
  self.wait("the restarted server to answer a read", 60_000UL, () => {
    find_task(self.state.tasks, created.id) is Some(task) &&
    task.updated_by == "agent-stdio" &&
    task.revision >= rebased.revision + 2
  })
  guard find_task(self.state.tasks, created.id) is Some(bumped) else {
    fail("the task vanished across the restart")
  }
  self.say("RESTARTED cache_rev=\{bumped.revision} by=\{bumped.updated_by}")
  ignore(desk_update(self.state, ReplayFrozen))
  self.wait("the replay to settle", 30_000UL, () => {
    self.state.frozen_intent() is None
  })
  guard self.state.driver.session().receipts.for_intent(
      frozen_id,
      scope=self.state.driver.session().identity,
    )
    is Some(receipt) else {
    fail("the replay produced no receipt for intent \{frozen_id}")
  }
  guard parse_task_item(receipt.decoded_output()) is Some(replayed) else {
    fail("the replayed receipt does not decode as a task")
  }
  if self.state.last_key != frozen_key {
    fail(
      "the replay minted a new key (\{self.state.last_key}) instead of reusing \{frozen_key}",
    )
  }
  // The receipt describes the write as it landed before the restart. Another
  // subject has written since, so the live row is strictly ahead of it, and a
  // replayed receipt must never drag the cache back to its own revision.
  //
  // Asserting *strictly* ahead is what makes this check real: if
  // `ReceiptRecord` were folded into `ResourceCache`, the two would be equal.
  if replayed.revision >= bumped.revision {
    fail(
      "the replay returned r\{replayed.revision}, which is not behind the live r\{bumped.revision}: the server did not replay the original receipt",
    )
  }
  // Read straight out of `ResourceCache`, with no refresh in between: a fresh
  // GET would report the live revision whether or not the receipt had been
  // folded in, and would prove nothing. If `ReceiptRecord` had reached the
  // cache, this would read the receipt's own older revision.
  guard self.state.cached("tasks_list", "all") is Some(cached_list) else {
    fail("the task list left the resource cache")
  }
  guard find_task(parse_task_list(cached_list), created.id) is Some(current) else {
    fail("the task left the cached list")
  }
  if current.revision != bumped.revision {
    fail(
      "the replayed receipt (r\{replayed.revision}) moved the cached list from r\{bumped.revision} to r\{current.revision}",
    )
  }
  self.say(
    "REPLAYED key=\{frozen_key} receipt_rev=\{replayed.revision} cache_rev=\{current.revision}",
  )
}

///|
fn run_smoke(args : DeskArgs) -> Unit raise {
  let state = build_state(
    base_url=args.url,
    db_path=args.db,
    server_bin=args.server_bin,
    token=args.token,
    trace=true,
  )
  let rig = {
    state,
    admin: @ob_macos.ClientPool::new(capacity=2, base_url=args.url),
    ticket: 0,
  }
  defer {
    state.sse.dispose()
    state.pool.dispose()
    rig.admin.dispose()
  }
  rig.say("START url=\{args.url} db=\{args.db} token=\{args.token}")

  // (1) First screen: the seeded tasks arrive and the change stream opens.
  rig.wait("the initial GET /tasks", 15_000UL, () => {
    state.tasks.length() >= 3 && state.edit_form_id != 0UL
  })
  rig.say("READY tasks=\{state.tasks.length()} selected=\{state.selected_id}")
  rig.wait("the SSE stream to reach Open", 15_000UL, () => {
    state.sse.phase is Live
  })
  rig.say("SSE_OPEN badge=\{state.sse.badge()}")

  // (2) Create a task through all five controls, including the write-only slot.
  let audit_marker = "desktop-audit-marker-91f3ad"
  ignore(desk_update(state, SwitchPane(CreateTask)))
  rig.type_into(true, "/title", "全控件新建任务 Native")
  rig.choose(true, "/status", "in_progress")
  rig.type_into(true, "/priority", "2")
  rig.toggle(true, "/needs_review", true)
  rig.write_audit(true, audit_marker)
  let create_draft = rig.draft_of(true)
  if create_draft.persistable_snapshot().stringify().contains(audit_marker) {
    fail("the write-only audit note leaked into persistable_snapshot()")
  }
  // Staged for the request, and only there.
  guard create_draft.staged_input_json() is Ok(staged) else {
    fail("the create draft does not normalize")
  }
  if !staged.stringify().contains(audit_marker) {
    fail("the audit note never reached the request body")
  }
  rig.say("AUDIT_STAGED_ONLY")
  let before_create = state.tasks.length()
  ignore(desk_update(state, SubmitCreate))
  rig.wait("POST /tasks to commit", 15_000UL, () => {
    state.tasks.length() > before_create && state.pane is EditTask
  })
  let created = rig.selected()
  if created.title != "全控件新建任务 Native" ||
    created.status != "in_progress" ||
    created.priority != 2 ||
    !created.needs_review {
    fail("the created task does not carry every control's value")
  }
  rig.say(
    "CREATED id=\{created.id} rev=\{created.revision} status=\{created.status} priority=\{created.priority}",
  )
  // The committed form must not keep the note staged for the next write.
  let fresh_create = rig.draft_of(true)
  if fresh_create.persistable_snapshot().stringify().contains(audit_marker) {
    fail("the reset create form still carries the audit note")
  }

  // (3) A cross-field 422: done while review is still pending.
  ignore(desk_update(state, SwitchPane(CreateTask)))
  rig.type_into(true, "/title", "Cross field refusal")
  rig.choose(true, "/status", "done")
  rig.toggle(true, "/needs_review", true)
  ignore(desk_update(state, SubmitCreate))
  rig.wait("the server's cross-field 422", 15_000UL, () => {
    state.create_errors.is_invalid("/needs_review")
  })
  rig.assert_ax_invalid("/needs_review", state.create_errors)
  state.reset_create_form()
  ignore(desk_update(state, SwitchPane(EditTask)))

  if args.harness {
    rig.cross_process_checks(created)
  } else {
    rig.say(
      "SKIP steps=4,5,6 reason=--harness not set (no drop proxy, no external agent)",
    )
  }

  // (7) Two-step confirmation, then a real DELETE.
  ignore(desk_update(state, SelectTask(created.id)))
  ignore(desk_update(state, AskDelete))
  if !state.confirm_delete {
    fail("the first press did not ask for confirmation")
  }
  ignore(desk_update(state, CancelDelete))
  if state.confirm_delete {
    fail("Cancel did not withdraw the confirmation")
  }
  ignore(desk_update(state, AskDelete))
  ignore(desk_update(state, ConfirmDelete))
  rig.wait("the task to be deleted", 20_000UL, () => {
    find_task(state.tasks, created.id) is None
  })
  rig.say("DELETED id=\{created.id}")
  rig.say("TASKDESK_SMOKE_PASS")
}
