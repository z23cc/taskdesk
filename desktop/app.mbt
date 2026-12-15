// TaskDesk application state and update.
//
// The whole window is one `op_binding` session: every read goes through
// `ResourceCache`, every write through a frozen intent, and the SSE link only
// ever asks for a refresh. Nothing here reaches into `DraftState` directly, so
// the dirty-draft, IME-composition and conflict-lock guarantees are the
// session's rather than this file's.

///|
#derive(Eq)
enum Pane {
  EditTask
  CreateTask
}

///|
/// Why a write is frozen, which decides what can get it unstuck.
///
/// `op_binding` reports these as two different `SettleDecision`s and offers no
/// reason on the intent itself, so the distinction is recorded here: replaying
/// is the main exit from an unknown outcome and a guaranteed dead end for a key
/// that is already bound to other arguments.
#derive(Eq, Debug)
enum FrozenKind {
  /// `FrozenForReconcile` / `RetryBudgetExhausted`: the write may have landed.
  OutcomeUnknown
  /// `KeyBoundToOtherArguments`: the server holds this key against a different
  /// payload, so the same key can never carry this one.
  KeyCollision
}

///|
/// The one frozen write, with everything the recovery area needs to act on it.
///
/// The key is captured here rather than read off `state.last_key`, which every
/// later settlement overwrites -- a refresh landing behind the banner would
/// otherwise retitle the frozen key to an unrelated one.
#derive(Eq, Debug)
struct FrozenRecord {
  intent_id : UInt64
  kind : FrozenKind
  key : String
  /// The form this intent was submitted from, so a decision can never be
  /// applied to a form the user has since opened on something else.
  form_id : UInt64
  op : String
}

///|
enum DeskMsg {
  EditField(@ob.FieldEvent)
  CreateField(@ob.FieldEvent)
  EditAudit(@base.TextInputEvent)
  CreateAudit(@base.TextInputEvent)
  Search(@base.TextInputEvent)
  SelectTask(String)
  SetStatusFilter(String)
  SwitchPane(Pane)
  RefreshList
  SubmitEdit
  SubmitCreate
  AskDelete
  ConfirmDelete
  CancelDelete
  /// Throw the open draft away and reopen the form on the server's own row.
  /// The only way out of a dirty draft that cannot be saved.
  DiscardDraft
  ConflictReload
  ConflictKeep
  /// The follow-up read behind the banner failed; ask for it again.
  ConflictRetryRefresh
  ConflictCancel
  ReplayFrozen
  ReconcileFrozen
  /// A read proved the outcome; close the frozen intent out.
  MarkReconciledFrozen
  AbandonFrozen
  ToggleReceipts
  CopyMcpCommand
  ToggleTheme
  /// Window height in pixels plus the backing scale, from the host. Only the
  /// height is carried: the columns are a fixed width and a flexible remainder,
  /// so nothing in the layout reads the window's width.
  Viewport(Int32, Float)
  /// The system switched between light and dark appearance.
  SetDark(Bool)
  Tick
}

///|
struct DeskState {
  base_url : String
  db_path : String
  server_bin : String
  copy_to_clipboard : (String) -> Bool
  driver : @ob.BindingDriver
  pool : @ob_macos.ClientPool
  sse : SseLink
  update_contract : @ob.OpContract
  create_contract : @ob.OpContract
  delete_contract : @ob.OpContract
  mut tasks : Array[TaskSummary]
  mut selected_id : String
  mut pane : Pane
  mut search : @base.TextInputModel
  mut status_filter : String
  mut edit_config : @ob.FieldBindingConfig[DeskMsg]
  mut edit_plans : Array[@ob.FieldPlan]
  mut edit_form_id : UInt64
  mut edit_view : @ob.FormViewState
  mut edit_errors : @ob.FieldErrors
  /// The write-only audit note lives here, never in `FormViewState` and never
  /// in `persistable_snapshot()`.
  mut edit_audit : @base.TextInputModel
  mut create_config : @ob.FieldBindingConfig[DeskMsg]
  create_plans : Array[@ob.FieldPlan]
  mut create_form_id : UInt64
  mut create_view : @ob.FormViewState
  mut create_errors : @ob.FieldErrors
  mut create_audit : @base.TextInputModel
  /// The committed text each audit slot was holding when its composition
  /// opened, so a cancelled IME session is told apart from a committed one.
  mut edit_audit_base : String?
  mut create_audit_base : String?
  mut pending_conflict_intent : UInt64?
  mut needs_conflict_refresh : Bool
  /// The open form edits a task the server no longer has, and is kept only
  /// because the user has unsaved work in it.
  mut selected_orphaned : Bool
  mut frozen : FrozenRecord?
  mut delete_form_id : UInt64
  mut last_key : String
  mut confirm_delete : Bool
  mut show_receipts : Bool
  mut status_line : String
  mut dark : Bool
  /// The live window height, tracked because the two scrolling panes need an
  /// explicit height: a percentage height does not clamp a flex item to its
  /// parent here, so the panes grew to fit their content, overflowed the window
  /// and never became scrollable.
  mut h_px : Int32
  mut scale : Float
  /// Marks the smoke run's observable milestones without a window.
  trace : Bool
}

///|
fn now_ms() -> UInt64 {
  @macos.host_now_ns() / 1_000_000UL
}

///|
/// One line the acceptance script reads off stdout. A piped stdout is block
/// buffered, so every marker is flushed as it is written.
fn DeskState::mark(self : DeskState, line : String) -> Unit {
  if self.trace {
    println("[taskdesk] \{line}")
    @macos.host_flush_stdout()
  }
}

// -- form construction ------------------------------------------------------

///|
fn edit_binding_config(
  task_id : String,
  revision : String?,
  audit : () -> @base.TextInputModel,
) -> @ob.FieldBindingConfig[DeskMsg] {
  @ob.FieldBindingConfig::new()
  .with_source(pointer="/id", source=ContextValue(@json.Json::string(task_id)))
  .with_source(pointer="/expected_revision", source=ResourceRevision(revision))
  .with_label(pointer="/title", label="Title (3-120 chars)")
  .with_label(pointer="/status", label="Status")
  .with_label(pointer="/priority", label="Priority (1 highest - 5 lowest)")
  .with_label(pointer="/needs_review", label="Needs human review")
  .with_label(pointer="/audit_note", label="Audit Note (write-only)")
  .with_order(["/title", "/status", "/priority", "/needs_review", "/audit_note"])
  .with_custom_widget(pointer="/audit_note", render=ctx => {
    audit_slot(ctx, audit(), ev => EditAudit(ev))
  })
}

///|
fn create_binding_config(
  audit : () -> @base.TextInputModel,
) -> @ob.FieldBindingConfig[DeskMsg] {
  @ob.FieldBindingConfig::new()
  .with_label(pointer="/title", label="Title (3-120 chars)")
  .with_label(pointer="/status", label="Status")
  .with_label(pointer="/priority", label="Priority (1 highest - 5 lowest)")
  .with_label(pointer="/needs_review", label="Needs human review")
  .with_label(pointer="/audit_note", label="Audit Note (write-only)")
  .with_order(["/title", "/status", "/priority", "/needs_review", "/audit_note"])
  .with_custom_widget(pointer="/audit_note", render=ctx => {
    audit_slot(ctx, audit(), ev => CreateAudit(ev))
  })
}

///|
fn delete_binding_config(
  task_id : String,
  revision : String?,
) -> @ob.FieldBindingConfig[DeskMsg] {
  @ob.FieldBindingConfig::new()
  .with_source(pointer="/id", source=ContextValue(@json.Json::string(task_id)))
  .with_source(pointer="/expected_revision", source=ResourceRevision(revision))
}

///|
fn rendered_pointers(plans : Array[@ob.FieldPlan]) -> Array[String] {
  plans.filter(p => p.rendered).map(p => p.pointer)
}

///|
/// The frozen intent's id, for the view and the recovery area.
fn DeskState::frozen_intent(self : DeskState) -> UInt64? {
  match self.frozen {
    Some(record) => Some(record.intent_id)
    None => None
  }
}

///|
/// True while a frozen write still owns the open edit form.
fn DeskState::edit_is_frozen(self : DeskState) -> Bool {
  match self.frozen {
    Some(record) =>
      record.form_id == self.edit_form_id && self.edit_form_id != 0UL
    None => false
  }
}

///|
/// Whether the edit form may be closed and reopened on another task.
///
/// Reopening a form throws its draft away. Three different paths used to do it
/// behind the user's back -- picking a card, a remote delete of the selected
/// task, and a create settling -- so the question is asked once, here, instead
/// of being re-decided at each call site.
///
/// A locked draft is one that is dirty or mid-composition: `is_locked()` is the
/// session's own test, and `DraftState` already refuses to let a refresh
/// overwrite such a draft, so honouring it here simply extends the same promise
/// to the paths that replace the whole form rather than refresh it.
///
/// A frozen write holding this form is also protected: its recovery depends on
/// the form instance that minted its key, so closing the form would strand it.
///
/// The user's own discards -- Reload from Server, Mark Reconciled, Abandon --
/// deliberately do not come through here.
fn DeskState::can_replace_edit_form(self : DeskState) -> Bool {
  if self.edit_form_id == 0UL {
    return true
  }
  if self.edit_is_frozen() {
    return false
  }
  match self.driver.draft(self.edit_form_id) {
    Some(draft) => !draft.is_locked()
    None => true
  }
}

///|
/// Re-open the edit form on `task`, discarding whatever draft was there.
fn DeskState::open_edit_form(self : DeskState, task : TaskSummary) -> Unit {
  if self.edit_form_id != 0UL {
    self.driver.close_form(self.edit_form_id)
  }
  self.edit_audit = @base.TextInputModel::new(text="")
  self.edit_audit_base = None
  let revision = task.revision.to_string()
  let config = edit_binding_config(task.id, Some(revision), () => {
    self.edit_audit
  })
  let plans = @ob.field_plans(contract=self.update_contract, config~)
  let seeded = config.seed_values(contract=self.update_contract)
  for pointer, value in summary_fields(task) {
    seeded[pointer] = value
  }
  let form_id = self.driver.open_form(
    contract=self.update_contract,
    base_revision=revision,
    values=seeded,
  )
  let draft = match self.driver.draft(form_id) {
    Some(d) => d
    None =>
      @ob.DraftState::new(
        form_instance_id=form_id,
        contract=self.update_contract,
        base_revision=revision,
        values=seeded,
      )
  }
  self.selected_id = task.id
  self.edit_config = config
  self.edit_plans = plans
  self.edit_form_id = form_id
  self.edit_view = @ob.FormViewState::new(
    form_instance_id=form_id,
    draft~,
    plans~,
  )
  self.edit_errors = @ob.FieldErrors::empty()
  self.pending_conflict_intent = None
  self.needs_conflict_refresh = false
  self.selected_orphaned = false
  self.confirm_delete = false
}

///|
fn DeskState::reset_create_form(self : DeskState) -> Unit {
  if self.create_form_id != 0UL {
    self.driver.close_form(self.create_form_id)
  }
  self.create_audit = @base.TextInputModel::new(text="")
  self.create_audit_base = None
  let seeded = self.create_config.seed_values(contract=self.create_contract)
  seeded["/title"] = RawText("")
  let form_id = self.driver.open_form(
    contract=self.create_contract,
    values=seeded,
  )
  let draft = match self.driver.draft(form_id) {
    Some(d) => d
    None =>
      @ob.DraftState::new(
        form_instance_id=form_id,
        contract=self.create_contract,
        values=seeded,
      )
  }
  self.create_form_id = form_id
  self.create_view = @ob.FormViewState::new(
    form_instance_id=form_id,
    draft~,
    plans=self.create_plans,
  )
  self.create_errors = @ob.FieldErrors::empty()
}

// -- reads -------------------------------------------------------------------

///|
fn DeskState::schedule_list_refresh(self : DeskState) -> Unit {
  let (_, events) = self.driver.begin_refresh(
    op_name="tasks_list",
    canonical_query="all",
    now_ms=now_ms(),
  )
  self.handle_events(events)
}

///|
/// Read one task. `tasks_get` binds its id into the path, which the driver
/// cannot project from an empty read input, so the request is supplied here.
fn DeskState::schedule_task_get(self : DeskState, id : String) -> Unit {
  let (_, events) = self.driver.begin_refresh_with(
    op_name="tasks_get",
    request=@ob.OpHttpRequest::new(verb=Get, path="/tasks/\{id}"),
    canonical_query=id,
    now_ms=now_ms(),
  )
  self.handle_events(events)
}

///|
fn DeskState::cached(
  self : DeskState,
  op_name : String,
  query : String,
) -> @json.Json? {
  let key = self.driver.session().identity.resource_key(
    op_name~,
    canonical_query=query,
  )
  match self.driver.session().resources.get(key) {
    Some(entry) => Some(entry.value())
    None => None
  }
}

///|
/// Fold a fresh `tasks_list` payload into the list and the open edit form.
fn DeskState::apply_list(self : DeskState) -> Unit {
  guard self.cached("tasks_list", "all") is Some(value) else { return }
  self.tasks = parse_task_list(value)
  if self.tasks.is_empty() {
    if self.can_replace_edit_form() {
      if self.edit_form_id != 0UL {
        self.driver.close_form(self.edit_form_id)
        self.edit_form_id = 0UL
        self.selected_id = ""
      }
    } else {
      self.orphan_selected("The last task was deleted remotely")
    }
    return
  }
  if self.edit_form_id == 0UL {
    self.open_edit_form(self.tasks[0])
    return
  }
  if find_task(self.tasks, self.selected_id) is Some(_) &&
    self.selected_orphaned {
    // It is back: recreated under the same id, or the delete we saw was a read
    // of a list that had not caught up. The draft was never touched, so the
    // form simply stops being an orphan.
    self.selected_orphaned = false
    self.status_line = "\{self.selected_id} is on the server again; your draft still applies"
  }
  guard find_task(self.tasks, self.selected_id) is Some(latest) else {
    // The selected task is gone -- deleted here or by an agent.
    //
    // A clean form follows the list. A form the user is still working in does
    // not: half-typed text, and especially an open IME composition, is work the
    // window cannot reproduce, and no remote event justifies discarding it. The
    // form stays exactly where it is and says so.
    if self.can_replace_edit_form() {
      self.open_edit_form(self.tasks[0])
    } else {
      self.orphan_selected("\{self.selected_id} was deleted remotely")
    }
    return
  }
  self.feed_edit_form(latest)
}

///|
/// Keep a draft whose task no longer exists, and tell the user plainly.
fn DeskState::orphan_selected(self : DeskState, why : String) -> Unit {
  self.selected_orphaned = true
  self.confirm_delete = false
  self.status_line = "\{why} - copy your draft, then press Discard Draft; saving it would fail"
  self.mark("DRAFT_ORPHANED id=\{self.selected_id}")
}

///|
/// Push server state into the open edit form.
///
/// Either as the conflict snapshot the banner is waiting for, or as an ordinary
/// `ResourceRefresh`, which `DraftState` refuses to apply over dirty or
/// composing fields.
fn DeskState::feed_edit_form(self : DeskState, latest : TaskSummary) -> Unit {
  if self.needs_conflict_refresh {
    self.needs_conflict_refresh = false
    let events = self.driver.edit(
      self.edit_form_id,
      ConflictDetected(
        intent_id=self.pending_conflict_intent,
        server_snapshot=server_snapshot_of(latest),
      ),
    )
    self.handle_events(events)
    self.status_line = "409 conflict: server is at r\{latest.revision} (\"\{latest.title}\", \{latest.status}, P\{latest.priority}) by \{latest.updated_by}. Reload or keep your draft."
    self.mark(
      "CONFLICT rev=\{latest.revision} actor=\{latest.updated_by} title=\{latest.title}",
    )
    return
  }
  let events = self.driver.edit(
    self.edit_form_id,
    ResourceRefresh(
      revision=Some(latest.revision.to_string()),
      values=summary_fields(latest),
    ),
  )
  self.handle_events(events)
  if self.driver.draft(self.edit_form_id) is Some(draft) {
    self.edit_view = self.edit_view.sync_from_draft(draft~)
  }
}

// -- driver events -----------------------------------------------------------

///|
fn DeskState::op_of_intent(self : DeskState, intent_id : UInt64) -> String {
  match self.driver.session().intents.get(intent_id) {
    Some(intent) => intent.op_name
    None => ""
  }
}

///|
/// Which open form an intent was submitted from.
///
/// A settlement is about one form instance, not about whichever pane happens to
/// be open when the reply lands. The user can pick another task, switch to the
/// create pane or have a card replaced by a remote change while a write is in
/// flight, and every one of those leaves the reply addressed to a form that is
/// no longer on screen -- so the owner is read off the intent itself.
fn DeskState::owner_of_intent(self : DeskState, intent_id : UInt64) -> UInt64 {
  match self.driver.session().intents.get(intent_id) {
    Some(intent) => intent.form_instance_id
    None => 0UL
  }
}

///|
/// True when the intent still belongs to the create form that is open now.
fn DeskState::intent_owns_create(self : DeskState, intent_id : UInt64) -> Bool {
  let owner = self.owner_of_intent(intent_id)
  owner != 0UL && owner == self.create_form_id
}

///|
/// True when the intent still belongs to the edit form that is open now.
fn DeskState::intent_owns_edit(self : DeskState, intent_id : UInt64) -> Bool {
  let owner = self.owner_of_intent(intent_id)
  owner != 0UL && owner == self.edit_form_id
}

///|
fn DeskState::handle_events(
  self : DeskState,
  events : Array[@ob.DriverEvent],
) -> Unit {
  for event in events {
    match event {
      Queried(ticket~, admission~) =>
        match (ticket.key.op_name, admission) {
          ("tasks_list", Accepted) => {
            self.apply_list()
            // A plain "Synced N tasks" must not bury what this refresh just
            // had to report: an unresolved conflict, or a draft whose task the
            // refresh found gone.
            if !self.needs_conflict_refresh &&
              !self.has_pending_conflict() &&
              !self.selected_orphaned {
              self.status_line = "Synced \{self.tasks.length()} tasks from \{self.base_url}"
            }
            self.mark("LIST count=\{self.tasks.length()}")
          }
          ("tasks_get", Accepted) =>
            if self.cached("tasks_get", ticket.key.canonical_query)
              is Some(value) &&
              parse_task_item(value) is Some(task) {
              if task.id == self.selected_id && self.edit_form_id != 0UL {
                self.feed_edit_form(task)
              }
              // Keep the list card in step with a single-task read.
              for i, row in self.tasks {
                if row.id == task.id {
                  self.tasks[i] = task
                }
              }
            }
          (op, DiscardedLate) =>
            self.status_line = "Ignored a late \{op} response"
          (op, DiscardedStaleEpoch) =>
            self.status_line = "Ignored a stale-epoch \{op} response"
          _ => ()
        }
      Settled(intent_id~, decision~, fault~) => {
        let op = self.op_of_intent(intent_id)
        if self.driver.session().intents.get(intent_id) is Some(intent) &&
          intent.replay_key() is Some(key) {
          self.last_key = key.as_str()
        }
        self.settle(intent_id, op, decision, fault)
      }
      FocusRequested(form_instance_id~, pointer~) =>
        if form_instance_id == self.edit_form_id {
          if self.driver.draft(self.edit_form_id) is Some(draft) {
            self.edit_view = self.edit_view.request_focus(
              pointer,
              plans=self.edit_plans,
              draft~,
            )
          }
        } else if form_instance_id == self.create_form_id {
          if self.driver.draft(self.create_form_id) is Some(draft) {
            self.create_view = self.create_view.request_focus(
              pointer,
              plans=self.create_plans,
              draft~,
            )
          }
        }
      ReadFailed(op_name~, reason~) =>
        self.status_line = "Read \{op_name} failed: \{reason}"
      Raised(effect~) =>
        match effect {
          Notice(RemoteUpdated(revision~)) =>
            if self.driver.draft(self.edit_form_id) is Some(draft) &&
              draft.is_locked() &&
              draft.pending_conflict() is None {
              let rev = revision.unwrap_or("?")
              self.status_line = "Remote moved to r\{rev}; your edits are protected"
              self.mark("DRAFT_PROTECTED remote_rev=\{rev}")
            }
          Notice(AccessRevoked) =>
            self.status_line = "Access revoked; cached reads cleared"
          _ => ()
        }
      RefreshSkipped(reason~, ..) =>
        self.status_line = "Refresh skipped: \{reason}"
      Unroutable(op_name~, ..) =>
        self.status_line = "No route registered for \{op_name}"
    }
  }
  if self.driver.draft(self.edit_form_id) is Some(draft) {
    self.edit_view = self.edit_view.sync_from_draft(draft~)
  }
  if self.driver.draft(self.create_form_id) is Some(draft) {
    self.create_view = self.create_view.sync_from_draft(draft~)
  }
}

///|
/// Record the one write that is stuck, with the key and form it was sent under.
fn DeskState::freeze(
  self : DeskState,
  intent_id : UInt64,
  kind : FrozenKind,
  op : String,
) -> Unit {
  self.frozen = Some({
    intent_id,
    kind,
    key: self.last_key,
    form_id: self.owner_of_intent(intent_id),
    op,
  })
}

///|
/// Release the freeze, but only for the intent that actually holds it.
///
/// Clearing it unconditionally was an escape hatch out of the reconcile lock:
/// any later settlement -- a refresh, a create in the other pane, a delete --
/// dropped the record while `op_binding` still held the key, so the form
/// unlocked, the next submit minted a *new* key, and the write that might
/// already have landed was sent a second time.
fn DeskState::clear_frozen(self : DeskState, intent_id : UInt64) -> Unit {
  if self.frozen is Some(record) && record.intent_id == intent_id {
    self.frozen = None
  }
}

///|
fn DeskState::has_pending_conflict(self : DeskState) -> Bool {
  self.driver.draft(self.edit_form_id) is Some(d) &&
  d.pending_conflict() is Some(_)
}

///|
fn DeskState::settle(
  self : DeskState,
  intent_id : UInt64,
  op : String,
  decision : @ob.SettleDecision,
  fault : @spec.Fault?,
) -> Unit {
  let known = if op == "tasks_create" {
    rendered_pointers(self.create_plans)
  } else {
    rendered_pointers(self.edit_plans)
  }
  match decision {
    Committed(received_at_seq~) => {
      self.mark(
        "SETTLED op=\{op} intent=\{intent_id} receipt=\{received_at_seq}",
      )
      self.clear_frozen(intent_id)
      self.pending_conflict_intent = None
      self.needs_conflict_refresh = false
      match op {
        "tasks_create" => {
          self.create_errors = @ob.FieldErrors::empty()
          let created = if self.driver.session().receipts.for_intent(
              intent_id,
              scope=self.driver.session().identity,
            )
            is Some(record) {
            parse_task_item(record.decoded_output())
          } else {
            None
          }
          let owned = self.intent_owns_create(intent_id)
          if owned {
            self.reset_create_form()
          }
          if owned && created is Some(task) {
            // Only the form is opened on the receipt. The list belongs to
            // `ResourceCache`, and the change stream has usually already
            // delivered this create by now, so appending it here would show the
            // new task twice until the next refresh replaced the list.
            //
            // Jumping to the new task is a convenience, so it yields to unsaved
            // work: otherwise `+ New Task` followed by a create would be a way
            // to walk away from a frozen or dirty edit form without being asked.
            if self.can_replace_edit_form() {
              self.open_edit_form(task)
              self.pane = EditTask
              self.status_line = "Created \{task.id} (receipt #\{received_at_seq}, key \{self.last_key})"
            } else {
              self.status_line = "Created \{task.id} (receipt #\{received_at_seq}); your unsaved edits are still open"
            }
          } else {
            self.status_line = "Created task (receipt #\{received_at_seq}, key \{self.last_key})"
          }
        }
        "tasks_delete" => {
          if self.delete_form_id != 0UL {
            self.driver.close_form(self.delete_form_id)
            self.delete_form_id = 0UL
          }
          self.confirm_delete = false
          let gone = self.selected_id
          if self.edit_form_id != 0UL {
            self.driver.close_form(self.edit_form_id)
            self.edit_form_id = 0UL
          }
          self.selected_id = ""
          self.status_line = "Deleted \{gone} (receipt #\{received_at_seq})"
        }
        _ => {
          self.edit_errors = @ob.FieldErrors::empty()
          // Reopened from the receipt rather than patched in place.
          //
          // The note is staged on the draft, and a receipt does not clear it,
          // so it would otherwise be resent with the next write. Clearing it
          // with an `EditField` would work, but every edit marks the draft
          // dirty, and `is_locked()` counts dirty -- so saving once would stop
          // every later remote refresh from applying. A fresh draft is clean by
          // construction.
          //
          // Only the form is reopened: the receipt describes the write as it
          // landed, which may be older than what the list already shows, so it
          // must never be written into `tasks`.
          let settled = if self.driver.session().receipts.for_intent(
              intent_id,
              scope=self.driver.session().identity,
            )
            is Some(record) {
            parse_task_item(record.decoded_output())
          } else {
            None
          }
          //
          // Only when this intent still owns the form on screen. A reply for a
          // task the user has since navigated away from must not reach into the
          // form they moved to: clearing that form's audit box would wipe a note
          // the user is still typing while leaving the staged value behind it,
          // breaking the one invariant the box has -- that what it shows is what
          // the draft will send.
          if self.intent_owns_edit(intent_id) {
            match settled {
              Some(task) if task.id == self.selected_id =>
                self.open_edit_form(task)
              // The receipt did not decode into a task. Reopening on the list
              // entry still resets the note from a clean draft; staging an
              // empty value instead would mark the draft dirty, and a dirty
              // draft stops accepting every later remote refresh.
              _ =>
                match find_task(self.tasks, self.selected_id) {
                  Some(task) => self.open_edit_form(task)
                  None => {
                    self.edit_audit = @base.TextInputModel::new(text="")
                    self.edit_audit_base = None
                    self.stage_audit(false, "")
                  }
                }
            }
          }
          self.status_line = "Saved (receipt #\{received_at_seq}, key \{self.last_key})"
        }
      }
      self.schedule_list_refresh()
    }
    RevisionConflict(..) => {
      self.clear_frozen(intent_id)
      // A delete refused on the revision is not an edit conflict.
      //
      // The conflict banner belongs to a draft being saved: it offers to reload
      // the server's fields or to keep yours. A delete has no fields, so feeding
      // its 409 into the edit form would hang that choice off a draft the user
      // never submitted, and `PendingConflictUnresolved` would then block saving
      // it until they answered a question about a write they did not make.
      if op == "tasks_delete" {
        self.confirm_delete = false
        if self.delete_form_id != 0UL {
          self.driver.close_form(self.delete_form_id)
          self.delete_form_id = 0UL
        }
        self.status_line = "Delete rejected (409): the task changed remotely, refreshed"
        self.mark("DELETE_CONFLICT id=\{self.selected_id}")
        self.schedule_list_refresh()
        if self.selected_id != "" {
          self.schedule_task_get(self.selected_id)
        }
      } else {
        self.pending_conflict_intent = Some(intent_id)
        self.needs_conflict_refresh = true
        self.status_line = "409 revision_conflict - reading the current task..."
        self.schedule_task_get(self.selected_id)
      }
    }
    FrozenForReconcile(intent_id~, reconcile_ops~) => {
      self.freeze(intent_id, OutcomeUnknown, op)
      let ops = reconcile_ops.join(", ")
      self.status_line = "Write outcome unknown (intent #\{intent_id}); replay key \{self.last_key} or reconcile [\{ops}]"
      self.mark("FROZEN intent=\{intent_id} key=\{self.last_key} op=\{op}")
    }
    RetryBudgetExhausted(intent_id~) => {
      // The session parks this in `PendingReconcile` exactly like an unknown
      // outcome, so it gets the same exits.
      self.freeze(intent_id, OutcomeUnknown, op)
      self.status_line = "In-flight retries exhausted (intent #\{intent_id}); replay or reconcile"
    }
    RetrySameKey(after_ms~, ..) => {
      let ms = after_ms.unwrap_or(0)
      self.status_line = "Server reported in_flight; retrying the same key in \{ms}ms"
    }
    FieldErrors(errors) => {
      self.clear_frozen(intent_id)
      let shown = match fault {
        Some(f) => @ob.FieldErrors::of_fault(f, known~)
        None => @ob.FieldErrors::of_field_errors(errors, known~)
      }
      if op == "tasks_create" {
        self.create_errors = shown
      } else {
        self.edit_errors = shown
      }
      let pointers = shown.pointers().join(", ")
      self.status_line = "Server rejected the write (422) at \{pointers}"
      self.mark("VALIDATION_422 pointers=\{pointers}")
    }
    Rejected(code~) => {
      self.clear_frozen(intent_id)
      let shown = match fault {
        Some(f) => @ob.FieldErrors::of_fault(f, known~)
        None => @ob.FieldErrors::empty()
      }
      if op == "tasks_create" {
        self.create_errors = shown
      } else {
        self.edit_errors = shown
      }
      self.status_line = "Rejected: \{code}"
      self.mark("REJECTED code=\{code}")
    }
    KeyBoundToOtherArguments(intent_id~) => {
      self.freeze(intent_id, KeyCollision, op)
      self.status_line = "Key \{self.last_key} is already bound to other arguments (intent #\{intent_id}); reconcile with a read or abandon it"
      self.mark(
        "KEY_COLLISION intent=\{intent_id} key=\{self.last_key} op=\{op}",
      )
    }
    AccessRevoked => {
      self.clear_frozen(intent_id)
      self.status_line = "401/403 access revoked; cached reads cleared"
    }
    UnknownIntent(_) | StaleIntent(_) => ()
  }
}

// -- the shared tick ---------------------------------------------------------

///|
/// One round of non-UI work: transport completions, SSE frames and the
/// reconnect timer. The window source and the smoke run both call exactly this,
/// so a headless run exercises the same loop the window does.
fn DeskState::tick(self : DeskState, now : UInt64) -> Bool {
  let mut progressed = false
  // The only `pump` in the application. Every helper below merely enqueues work
  // -- `begin_refresh`, `submit`, `resolve` -- and lets this one round drive the
  // transport, because a pump inside a helper returns driver events too, and a
  // settlement that landed in one of those rounds would have to be forwarded by
  // hand or be lost. One call site means there is nothing to forget.
  let events = self.driver.pump(self.pool, now_ms=now)
  if !events.is_empty() {
    self.handle_events(events)
    progressed = true
  }
  let sse = self.sse.tick(now)
  if sse.redraw {
    progressed = true
  }
  if sse.last_change != "" {
    self.status_line = "SSE: \{sse.last_change}"
    self.mark("SSE_CHANGED \{sse.last_change} seq=\{self.sse.last_seq}")
  } else if sse.redraw {
    self.status_line = "SSE \{self.sse.badge()}: \{self.sse.note}"
  }
  if sse.full_reload {
    // A gap, so the next connect drops its cursor and the list is reloaded in
    // full rather than resumed from an id that would skip the missed writes.
    self.mark("SSE_RESYNC seq=\{self.sse.last_seq}")
  }
  if sse.refresh_list {
    self.schedule_list_refresh()
    progressed = true
  }
  progressed
}

// -- update ------------------------------------------------------------------

///|
fn DeskState::submit_form(
  self : DeskState,
  form_id : UInt64,
  plans : Array[@ob.FieldPlan],
  label : String,
) -> Bool {
  let blocks = @ob.submit_blocks(plans)
  if !blocks.is_empty() {
    let shown = @ob.FieldErrors::empty().with_blocks(blocks)
    if label == "tasks_create" {
      self.create_errors = shown
    } else {
      self.edit_errors = shown
    }
    self.status_line = "Blocked by the view's submit gate"
    return false
  }
  let (outcome, events) = self.driver.submit(form_id, now_ms=now_ms())
  self.handle_events(events)
  match outcome {
    Submitted(intent_id~) => {
      if self.driver.session().intents.get(intent_id) is Some(intent) &&
        intent.replay_key() is Some(key) {
        self.last_key = key.as_str()
      }
      self.status_line = "\{label} in flight (key \{self.last_key})..."
      true
    }
    Blocked(NormalizationFailed(errors)) => {
      let shown = @ob.FieldErrors::of_field_errors(
        errors,
        known=rendered_pointers(plans),
      )
      if label == "tasks_create" {
        self.create_errors = shown
      } else {
        self.edit_errors = shown
      }
      self.status_line = "Local validation failed before sending anything"
      self.mark("LOCAL_INVALID pointers=\{shown.pointers().join(", ")}")
      false
    }
    Blocked(ComposingInProgress(_)) => {
      self.status_line = "Finish the input-method composition before saving"
      false
    }
    Blocked(PendingConflictUnresolved) => {
      self.status_line = "Resolve the conflict banner before saving"
      false
    }
    Blocked(ReconcileLockHeld(intent_id~)) => {
      self.status_line = "Intent #\{intent_id} is frozen; replay or abandon it first"
      false
    }
    Blocked(_) => {
      self.status_line = "The session guard blocked this submission"
      false
    }
  }
}

///|
fn DeskState::apply_field_event(
  self : DeskState,
  create : Bool,
  event : @ob.FieldEvent,
) -> Unit {
  let form_id = if create { self.create_form_id } else { self.edit_form_id }
  guard self.driver.draft(form_id) is Some(draft) else { return }
  let view = if create { self.create_view } else { self.edit_view }
  let (next_view, draft_events) = view.apply(event, draft~)
  if create {
    self.create_view = next_view.clear_focus_request()
  } else {
    self.edit_view = next_view.clear_focus_request()
  }
  for draft_event in draft_events {
    self.handle_events(self.driver.edit(form_id, draft_event))
  }
  if !draft_events.is_empty() {
    if create {
      self.create_errors = @ob.FieldErrors::empty()
    } else {
      self.edit_errors = @ob.FieldErrors::empty()
    }
  }
}

///|
/// Stage the audit note's committed text on the draft.
///
/// Empty maps to `Absent`, not to `RawText("")`: the field is optional, and an
/// empty string is a value the server would have to validate rather than the
/// absence of one.
fn DeskState::stage_audit(
  self : DeskState,
  create : Bool,
  text : String,
) -> Unit {
  let value : @ob.FieldDraft = if text == "" { Absent } else { RawText(text) }
  let form_id = if create { self.create_form_id } else { self.edit_form_id }
  self.handle_events(
    self.driver.edit(form_id, EditField(pointer=AUDIT_POINTER, value~)),
  )
}

///|
/// Translate one audit-box event into draft events, without letting the text
/// near `FormViewState`.
///
/// This mirrors `op_binding/view/state.mbt`'s own translation for bound text
/// controls, because a custom widget opts out of that machinery and inherits
/// none of it. The marked range is the whole signal:
///
///   * unmarked -> marked: `CompositionStart`, then `CompositionUpdate`
///   * marked   -> marked: `CompositionUpdate`
///   * marked   -> unmarked: `CompositionCommit`, or `CompositionCancel` when
///     the text came back to where the composition started
///   * unmarked -> unmarked: `EditField`, and *only* when the committed text
///     actually changed
///
/// The last rule is the one that matters most here. Emitting `EditField` for
/// every event -- which is what a caret move, a click or a focus change also
/// produces -- marked the draft dirty without a single character being typed,
/// and a dirty draft refuses every later remote refresh. Clicking the audit box
/// was enough to silently freeze the form's live sync.
///
/// Without the composition branches an IME session was reported as a series of
/// plain edits, so `is_composing()` stayed false, the submit gate let a
/// half-composed note through, and a cancelled composition left its candidate
/// text staged.
fn DeskState::apply_audit_event(
  self : DeskState,
  create : Bool,
  event : @base.TextInputEvent,
) -> Unit {
  let before = if create { self.create_audit } else { self.edit_audit }
  let (after, _) = @base.text_input_update(before, event)
  if create {
    self.create_audit = after
  } else {
    self.edit_audit = after
  }
  let was = before.edit.has_marked()
  let now = after.edit.has_marked()
  let text = after.edit.committed_text()
  let form_id = if create { self.create_form_id } else { self.edit_form_id }
  if now {
    if !was {
      let opened = before.edit.committed_text()
      if create {
        self.create_audit_base = Some(opened)
      } else {
        self.edit_audit_base = Some(opened)
      }
      self.handle_events(
        self.driver.edit(form_id, CompositionStart(pointer=AUDIT_POINTER)),
      )
    }
    self.handle_events(
      self.driver.edit(
        form_id,
        CompositionUpdate(pointer=AUDIT_POINTER, value=RawText(text)),
      ),
    )
    return
  }
  if was {
    let opened = if create {
      self.create_audit_base
    } else {
      self.edit_audit_base
    }
    let base = opened.unwrap_or("")
    if create {
      self.create_audit_base = None
    } else {
      self.edit_audit_base = None
    }
    let value : @ob.FieldDraft = if text == "" { Absent } else { RawText(text) }
    let event : @ob.DraftEvent = if text == base {
      CompositionCancel(pointer=AUDIT_POINTER, value~)
    } else {
      CompositionCommit(pointer=AUDIT_POINTER, value~)
    }
    self.handle_events(self.driver.edit(form_id, event))
    return
  }
  // The control moved, the value did not.
  if text == before.edit.committed_text() {
    return
  }
  self.stage_audit(create, text)
  // A real edit answers whatever the server said about this field last time.
  if create {
    self.create_errors = @ob.FieldErrors::empty()
  } else {
    self.edit_errors = @ob.FieldErrors::empty()
  }
}

///|
fn desk_update(state : DeskState, msg : DeskMsg) -> DeskState {
  match msg {
    Tick => state
    EditField(event) => {
      state.apply_field_event(false, event)
      state
    }
    CreateField(event) => {
      state.apply_field_event(true, event)
      state
    }
    EditAudit(event) => {
      state.apply_audit_event(false, event)
      state
    }
    CreateAudit(event) => {
      state.apply_audit_event(true, event)
      state
    }
    Search(event) => {
      let (next, _) = @base.text_input_update(state.search, event)
      state.search = next
      state
    }
    SelectTask(id) => {
      if id == state.selected_id && state.pane is EditTask {
        return state
      }
      guard find_task(state.tasks, id) is Some(task) else { return state }
      // A frozen write is pinned to the form that minted its key, so walking
      // away from that form would strand the intent with no way to replay,
      // reconcile or abandon it -- and the next submit would mint a second key
      // for a write that may already have landed.
      if state.edit_is_frozen() {
        state.status_line = "Intent #\{state.frozen_intent().unwrap_or(0UL)} is frozen on \{state.selected_id}: replay, reconcile or abandon it before switching task"
        state.mark("SELECT_BLOCKED reason=frozen id=\{id}")
        return state
      }
      if !state.can_replace_edit_form() {
        state.status_line = "\{state.selected_id} has unsaved edits: save them, or press Discard Draft, before switching task"
        state.mark("SELECT_BLOCKED reason=dirty id=\{id}")
        return state
      }
      state.open_edit_form(task)
      state.pane = EditTask
      state.status_line = "Selected \{task.id} (r\{task.revision}, by \{task.updated_by})"
      state
    }
    SetStatusFilter(status) => {
      state.status_filter = status
      state
    }
    SwitchPane(pane) => {
      state.pane = pane
      if pane is CreateTask {
        state.confirm_delete = false
      }
      state
    }
    RefreshList => {
      state.status_line = "Refreshing GET /tasks..."
      state.schedule_list_refresh()
      state
    }
    SubmitEdit => {
      ignore(
        state.submit_form(state.edit_form_id, state.edit_plans, "tasks_update"),
      )
      state
    }
    SubmitCreate => {
      ignore(
        state.submit_form(
          state.create_form_id,
          state.create_plans,
          "tasks_create",
        ),
      )
      state
    }
    AskDelete => {
      state.confirm_delete = true
      state.status_line = "Confirm deleting \{state.selected_id}?"
      state
    }
    CancelDelete => {
      state.confirm_delete = false
      state.status_line = "Delete cancelled"
      state
    }
    ConfirmDelete => {
      guard find_task(state.tasks, state.selected_id) is Some(task) else {
        state.confirm_delete = false
        return state
      }
      if state.delete_form_id != 0UL {
        state.driver.close_form(state.delete_form_id)
      }
      let revision = task.revision.to_string()
      let config = delete_binding_config(task.id, Some(revision))
      let plans = @ob.field_plans(contract=state.delete_contract, config~)
      let form_id = state.driver.open_form(
        contract=state.delete_contract,
        base_revision=revision,
        values=config.seed_values(contract=state.delete_contract),
      )
      state.delete_form_id = form_id
      ignore(state.submit_form(form_id, plans, "tasks_delete"))
      state
    }
    DiscardDraft => {
      // The exit the dirty-draft gate needs.
      //
      // Refusing to replace a dirty form protects the user's work, but only if
      // there is some way to say "I am done with it". Without this, a draft that
      // cannot be saved -- its task deleted remotely, or a 422 the user does not
      // want to fix -- locked the whole window: every card click was refused,
      // Save and Delete were disabled, and creating a task would not open either.
      //
      // Deliberately not gated on `can_replace_edit_form()`: being dirty is the
      // reason this exists. A frozen write is still protected, because its
      // recovery depends on the form instance that minted its key.
      if state.edit_is_frozen() {
        state.status_line = "Intent #\{state.frozen_intent().unwrap_or(0UL)} is frozen: replay, reconcile or abandon it first"
        return state
      }
      let fallback = match find_task(state.tasks, state.selected_id) {
        Some(task) => Some(task)
        None => if state.tasks.is_empty() { None } else { Some(state.tasks[0]) }
      }
      match fallback {
        Some(task) => {
          state.open_edit_form(task)
          state.status_line = "Discarded the draft; the form is back on \{task.id} at r\{task.revision}"
        }
        None => {
          if state.edit_form_id != 0UL {
            state.driver.close_form(state.edit_form_id)
            state.edit_form_id = 0UL
          }
          state.selected_id = ""
          state.selected_orphaned = false
          state.confirm_delete = false
          state.status_line = "Discarded the draft; there are no tasks left to edit"
        }
      }
      state.edit_errors = @ob.FieldErrors::empty()
      state.mark("DRAFT_DISCARDED")
      state
    }
    ConflictReload => {
      if state.driver.draft(state.edit_form_id) is Some(draft) {
        state.handle_events(
          state.driver.edit(
            state.edit_form_id,
            ConfirmConflict(
              action=ReloadFromServer,
              confirmed_edit_gen=draft.edit_gen,
            ),
          ),
        )
        state.edit_errors = @ob.FieldErrors::empty()
        state.pending_conflict_intent = None
        // Discarding the draft has to discard the note with it.
        //
        // `ReloadFromServer` replaces the editable fields from the snapshot, but
        // `/audit_note` is write-only, so it is in no snapshot and the staged
        // value survived untouched -- an empty box above a note that the next
        // save would still have sent, attached to fields the user had just
        // agreed to throw away. Reopening on the server's own task is what
        // guarantees it is gone, from the box and from the draft alike.
        let reloaded = match state.cached("tasks_get", state.selected_id) {
          Some(value) => parse_task_item(value)
          None => find_task(state.tasks, state.selected_id)
        }
        match reloaded {
          Some(task) => state.open_edit_form(task)
          None => {
            state.edit_audit = @base.TextInputModel::new(text="")
            state.edit_audit_base = None
            state.stage_audit(false, "")
          }
        }
        state.status_line = "Reloaded the server's task into the form; the audit note was cleared"
        state.mark("CONFLICT_RELOADED id=\{state.selected_id}")
      }
      state
    }
    ConflictRetryRefresh => {
      // The read behind the banner failed. Without this the banner sat on an
      // empty snapshot with both of its buttons disabled, and the form stayed
      // locked by `PendingConflictUnresolved` with no way out at all.
      state.needs_conflict_refresh = true
      state.status_line = "Reading the current task again..."
      if state.selected_id != "" {
        state.schedule_task_get(state.selected_id)
      }
      state.schedule_list_refresh()
      state
    }
    ConflictCancel => {
      state.handle_events(
        state.driver.edit(state.edit_form_id, DismissConflict),
      )
      state.pending_conflict_intent = None
      state.needs_conflict_refresh = false
      state.status_line = "Dismissed the conflict; your draft is unchanged and still unsaved"
      state
    }
    ConflictKeep => {
      if state.driver.draft(state.edit_form_id) is Some(draft) {
        state.handle_events(
          state.driver.edit(
            state.edit_form_id,
            ConfirmConflict(
              action=KeepLocalDraft,
              confirmed_edit_gen=draft.edit_gen,
            ),
          ),
        )
        state.pending_conflict_intent = None
        state.status_line = "Kept your draft on the new revision; press Save to submit"
        state.mark("CONFLICT_KEPT")
      }
      state
    }
    ReplayFrozen => {
      guard state.frozen is Some(record) else { return state }
      // Replaying a collided key resends the payload the server already refused
      // for that key, so it can only collide again. The button is hidden in
      // that case; this is the guard behind it.
      if record.kind is KeyCollision {
        state.status_line = "Key \{record.key} is bound to other arguments: replaying it would be refused again. Reconcile with a read, or abandon it."
        return state
      }
      state.handle_events(
        state.driver.resolve(record.intent_id, ReplaySameKey, now_ms=now_ms()),
      )
      state.status_line = "Replaying intent #\{record.intent_id} under key \{record.key}..."
      state.mark("REPLAY intent=\{record.intent_id} key=\{record.key}")
      state
    }
    ReconcileFrozen => {
      state.status_line = "Reconciling with GET /tasks..."
      state.schedule_list_refresh()
      if state.selected_id != "" {
        state.schedule_task_get(state.selected_id)
      }
      state
    }
    MarkReconciledFrozen => {
      guard state.frozen is Some(record) else { return state }
      // `BindingSession::resolve` returns no events for this action, so nothing
      // will arrive later to release the freeze: it is cleared here, or the
      // recovery area never closes and the form stays locked for good.
      state.handle_events(
        state.driver.resolve(record.intent_id, MarkReconciled, now_ms=now_ms()),
      )
      state.frozen = None
      state.confirm_delete = false
      // The read the user just checked is the truth now, so the form is reopened
      // on it rather than left holding the frozen submission's draft.
      match find_task(state.tasks, state.selected_id) {
        Some(task) => state.open_edit_form(task)
        None => ()
      }
      state.status_line = "Closed intent #\{record.intent_id} out against the read (key \{record.key} stays spent)"
      state.mark("RECONCILED intent=\{record.intent_id} key=\{record.key}")
      state
    }
    AbandonFrozen => {
      guard state.frozen is Some(record) else { return state }
      state.handle_events(
        state.driver.resolve(record.intent_id, Abandon, now_ms=now_ms()),
      )
      state.frozen = None
      state.confirm_delete = false
      state.status_line = "Abandoned intent #\{record.intent_id}; the form is editable again"
      state.mark("ABANDONED intent=\{record.intent_id}")
      state
    }
    ToggleReceipts => {
      state.show_receipts = !state.show_receipts
      state
    }
    CopyMcpCommand => {
      let command = stdio_mcp_command(state.server_bin, state.db_path)
      if (state.copy_to_clipboard)(command) {
        state.status_line = "Copied to the clipboard: \{command}"
      } else {
        state.status_line = "Could not reach the clipboard; the command is \{command}"
      }
      state
    }
    ToggleTheme => {
      state.dark = !state.dark
      state
    }
    SetDark(is_dark) => {
      state.dark = is_dark
      state
    }
    Viewport(h_px, scale) => {
      state.h_px = h_px
      if scale > 0.0 {
        state.scale = scale
      }
      state
    }
  }
}

// -- construction ------------------------------------------------------------

///|
fn build_state(
  base_url~ : String,
  db_path~ : String,
  server_bin~ : String,
  token~ : String,
  trace~ : Bool,
  copy_to_clipboard~ : (String) -> Bool = @macos.clipboard_set_text,
) -> DeskState {
  // Normalized again at the single point where the origin becomes a transport,
  // a stream and an `IntentScope` at once, so a caller that bypasses the CLI --
  // every unit test does -- cannot file receipts under a second spelling of the
  // same server.
  let base_url = normalize_base_url(base_url)
  let update_contract = task_update_contract()
  let create_contract = task_create_contract()
  let delete_contract = task_delete_contract()
  let session = @ob.BindingSession::new(
    identity=@ob.IntentScope::new(
      service_origin=base_url,
      tenant="local",
      subject=token,
    ),
    keys=@ob.KeyMint::new(@ob.SequenceKeySource::new(prefix="desk")),
  )
  let driver = @ob.BindingDriver::new(
    session~,
    credentials=@ob.Credentials::bearer(token),
  )
  register_routes(driver)
  let blank_audit = @base.TextInputModel::new(text="")
  let seed_create_config = create_binding_config(() => blank_audit)
  let create_plans = @ob.field_plans(
    contract=create_contract,
    config=seed_create_config,
  )
  let seed_edit_config = edit_binding_config("tsk_none", None, () => blank_audit)
  let edit_plans = @ob.field_plans(
    contract=update_contract,
    config=seed_edit_config,
  )
  let idle_draft = @ob.DraftState::new(
    form_instance_id=0UL,
    contract=update_contract,
  )
  let state : DeskState = {
    base_url,
    db_path,
    server_bin,
    copy_to_clipboard,
    driver,
    pool: @ob_macos.ClientPool::new(capacity=4, base_url~),
    sse: SseLink::new(base_url, token),
    update_contract,
    create_contract,
    delete_contract,
    tasks: [],
    selected_id: "",
    pane: EditTask,
    search: @base.TextInputModel::new(text=""),
    status_filter: "all",
    edit_config: seed_edit_config,
    edit_plans,
    edit_form_id: 0UL,
    edit_view: @ob.FormViewState::new(
      form_instance_id=0UL,
      draft=idle_draft,
      plans=edit_plans,
    ),
    edit_errors: @ob.FieldErrors::empty(),
    edit_audit: blank_audit,
    create_config: seed_create_config,
    create_plans,
    create_form_id: 0UL,
    create_view: @ob.FormViewState::new(
      form_instance_id=0UL,
      draft=idle_draft,
      plans=create_plans,
    ),
    create_errors: @ob.FieldErrors::empty(),
    create_audit: blank_audit,
    edit_audit_base: None,
    create_audit_base: None,
    pending_conflict_intent: None,
    needs_conflict_refresh: false,
    selected_orphaned: false,
    frozen: None,
    delete_form_id: 0UL,
    last_key: "",
    confirm_delete: false,
    show_receipts: false,
    status_line: "Connecting to \{base_url}...",
    dark: true,
    // The window `main` asks for; replaced by the host's first
    // `ViewportChanged`, which arrives before the first frame is presented.
    h_px: 720,
    scale: 1.0,
    trace,
  }
  // The custom audit widgets have to read the live models rather than the
  // placeholder captured above, which never changes.
  state.create_config = create_binding_config(() => state.create_audit)
  state.reset_create_form()
  state.schedule_list_refresh()
  state
}
