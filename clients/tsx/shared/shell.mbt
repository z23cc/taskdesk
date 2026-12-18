///|
priv struct FooterNotice {
  seq : UInt64
  text : String
}

///|
priv struct WriteRefusal {
  intent : UInt64
  notice : FooterNotice
}

///|
priv struct ShellState {
  mut creating : Bool
  mut confirming : String?
  mut filter : String
  mut query : String
  mut dark : Bool
  mut notice_seq : UInt64
  mut read_notice : FooterNotice
  mut write_notice : FooterNotice?
  mut interaction_notice : FooterNotice?
  refusals : Map[Int32, WriteRefusal]
  mut shown_status : String
  mut list_height : Float
  mut mcp_command : String?
  mut copy : (String, (Bool) -> Unit) -> Unit
  mut footer_h : Int32
  mut theme_h : Int32
  mut copy_h : Int32
  mut delete_h : Int32
  mut save_h : Int32
  mut create_h : Int32
  mut edit_pane_h : Int32
  mut create_pane_h : Int32
  mut ask_h : Int32
  mut confirm_h : Int32
  recovery : RecoveryPanel
  pending : Set[Int32]
  validation : FixedArray[Int32]
  validation_text : FixedArray[Int32]
}

///|
fn ShellState::new() -> ShellState {
  {
    creating: false,
    confirming: None,
    filter: "all",
    query: "",
    dark: false,
    notice_seq: 0UL,
    read_notice: { seq: 0UL, text: "Connecting to TaskDesk...", },
    write_notice: None,
    interaction_notice: None,
    refusals: Map([]),
    shown_status: "",
    list_height: 0.0,
    mcp_command: None,
    copy: (_, done) => done(false),
    footer_h: 0,
    theme_h: 0,
    copy_h: 0,
    delete_h: 0,
    save_h: 0,
    create_h: 0,
    edit_pane_h: 0,
    create_pane_h: 0,
    ask_h: 0,
    confirm_h: 0,
    recovery: RecoveryPanel::new(),
    pending: Set([]),
    validation: FixedArray::make(10, 0),
    validation_text: FixedArray::make(10, 0),
  }
}

///|
fn SliceController::mount_shell(self : SliceController) -> Unit {
  let host = self.host
  let shell = self.shell
  shell.footer_h = host.text_handle_by_style(STYLE_STATUS_LINE).unwrap_or(0)
  shell.theme_h = host.text_handle_by_style(STYLE_THEME_BUTTON).unwrap_or(0)
  shell.copy_h = host.text_handle_by_style(STYLE_COPY_BUTTON).unwrap_or(0)
  shell.delete_h = host.text_handle_by_style(STYLE_DELETE_BUTTON).unwrap_or(0)
  shell.save_h = host.text_handle_by_style(STYLE_SAVE_BUTTON).unwrap_or(0)
  shell.create_h = host.text_handle_by_style(STYLE_CREATE_BUTTON).unwrap_or(0)
  shell.edit_pane_h = host.box_handle_by_style(STYLE_EDIT_PANE).unwrap_or(0)
  shell.create_pane_h = host.box_handle_by_style(STYLE_CREATE_PANE).unwrap_or(0)
  shell.ask_h = host.box_handle_by_style(STYLE_DELETE_ASK).unwrap_or(0)
  shell.confirm_h = host.box_handle_by_style(STYLE_DELETE_CONFIRM).unwrap_or(0)
  self.sync_copy_button()
  self.sync_panes()
  self.mount_recovery()
  for style = 70; style < 80; style = style + 1 {
    shell.validation[style - 70] = host.box_handle_by_style(style).unwrap_or(0)
    shell.validation_text[style - 70] = host
      .text_handle_by_style(style)
      .unwrap_or(0)
  }
}

///|
fn SliceController::sync_panes(self : SliceController) -> Unit {
  let shell = self.shell
  let confirming = shell.confirming is Some(_)
  for
    (h, show) in [
      (shell.edit_pane_h, !shell.creating),
      (shell.create_pane_h, shell.creating),
      (shell.ask_h, !confirming),
      (shell.confirm_h, confirming),
    ] {
    if h > 0 {
      self.host.nb_rt_set_visible(h, show.to_int()) |> ignore
    }
  }
}

///|
pub fn SliceController::configure_mcp(
  self : SliceController,
  server : String,
  db : String,
  copy : (String, (Bool) -> Unit) -> Unit,
) -> Unit {
  self.shell.mcp_command = stdio_mcp_command(server, db)
  self.shell.copy = copy
  self.sync_copy_button()
}

///|
fn SliceController::sync_copy_button(self : SliceController) -> Unit {
  let h = self.shell.copy_h
  if h > 0 {
    let configured = self.shell.mcp_command is Some(_)
    self.host.set_action_enabled(h, configured) |> ignore
    let label = if configured {
      "Copy STDIO MCP Cmd"
    } else {
      "STDIO MCP unavailable (server and DB paths required)"
    }
    self.host.nb_rt_set_text(h, label) |> ignore
  }
}

///|
fn SliceController::copy_mcp(self : SliceController) -> Unit {
  guard self.shell.mcp_command is Some(command) else { return }
  (self.shell.copy)(command, success => {
    self.shell.record_interaction_notice(
      if success {
        "Copied to the clipboard: " + command
      } else {
        "Could not reach the clipboard; the command is " + command
      },
    )
  })
}

///|
fn SliceController::toggle_theme(self : SliceController) -> Unit {
  self.shell.dark = !self.shell.dark
  register_styles(self.host, dark=self.shell.dark, filter=self.shell.filter)
  if self.shell.theme_h > 0 {
    self.host.nb_rt_set_text(
      self.shell.theme_h,
      if self.shell.dark {
        "Light"
      } else {
        "Dark"
      },
    )
    |> ignore
  }
}

///|
fn SliceController::set_filter(self : SliceController, filter : String) -> Unit {
  if self.shell.filter != filter {
    self.shell.filter = filter
    self.rows_owed = true
    register_styles(self.host, dark=self.shell.dark, filter~)
  }
  let name = match filter {
    "open" => "Open"
    "in_progress" => "In Progress"
    "blocked" => "Blocked"
    "done" => "Done"
    _ => "All"
  }
  self.shell.record_interaction_notice("Showing " + name + " tasks")
}

///|
fn SliceController::filtered_rows(self : SliceController) -> Array[TaskRow] {
  filter_tasks(self.feed.rows(), self.shell.query, self.shell.filter)
}

///|
fn SliceController::status_line(self : SliceController) -> String {
  if self.forms.write_block() is Some(block) {
    return block
  }
  let shell = self.shell
  // An unresolved refusal from the visible pane outranks ordinary feedback.
  // A refusal stays tied to the intent that produced it.
  let mut unresolved = FooterNotice::{ seq: 0UL, text: "", }
  let create = self.operation_form(CREATE_OP)
  for form, refusal in shell.refusals {
    if (form == create) == shell.creating &&
      self.forms.submit_result(form) is Some(result) &&
      result.intent_id == refusal.intent &&
      result.outcome is Refused(reason~, ..) &&
      (
        reason != RevisionConflict ||
        self.form_status(form) is Some({ has_conflict: true, .. })
      ) &&
      refusal.notice.seq > unresolved.seq {
      unresolved = refusal.notice
    }
  }
  if unresolved.seq > 0UL {
    return unresolved.text
  }
  let mut latest = shell.read_notice
  if shell.write_notice is Some(notice) && notice.seq > latest.seq {
    latest = notice
  }
  if shell.interaction_notice is Some(notice) && notice.seq > latest.seq {
    latest = notice
  }
  latest.text
}

///|
fn SliceController::shell_tick(self : SliceController) -> Bool {
  let shell = self.shell
  let block = self.forms.write_block()
  let orphaned = self.forms.slots.get(self.edit_form())
    is Some({ orphaned: true, .. })
  for (action, enabled) in [(shell.save_h, !orphaned), (shell.create_h, true)] {
    if action > 0 {
      self.host.set_action_enabled(action, enabled && block is None) |> ignore
    }
  }
  if shell.delete_h > 0 {
    self.host.set_action_enabled(
      shell.delete_h,
      self.can_delete() &&
      self.feed.find(self.forms.task_of(self.edit_form())) is Some(_),
    )
    |> ignore
  }
  let query = self.forms.search()
  if shell.query != query {
    shell.query = query
    self.rows_owed = true
  }
  let mut changed = false
  let (_, viewport_h) = self.host.driver().viewport()
  let height = (viewport_h - list_chrome_height()).max(1.0)
  if self.list_h > 0 &&
    shell.list_height != height &&
    self.host.set_vlist_viewport_height(self.list_h, height.to_double()) ==
    @runtime_abi.OK {
    shell.list_height = height
    changed = true
  }
  let status = self.status_line()
  if shell.footer_h > 0 &&
    status != shell.shown_status &&
    self.host.nb_rt_set_text(shell.footer_h, status) == @runtime_abi.OK {
    shell.shown_status = status
    changed = true
  }
  self.sync_recovery() || changed
}

///|
fn SliceController::operation_form(
  self : SliceController,
  op : String,
) -> Int32 {
  let mut oldest = 0
  for id, slot in self.forms.slots {
    if slot.op_name == op && (oldest == 0 || id < oldest) {
      oldest = id
    }
  }
  oldest
}

///|
fn SliceController::write_forms(self : SliceController) -> Array[Int32] {
  [
    self.edit_form(),
    self.operation_form(CREATE_OP),
    self.operation_form(DELETE_OP),
  ]
}

///|
pub fn SliceController::writes_in_flight(self : SliceController) -> Bool {
  for form in self.write_forms() {
    if form > 0 && self.forms.in_flight(form) {
      return true
    }
  }
  false
}

///|
fn SliceController::can_replace_edit(self : SliceController) -> Bool {
  let edit = self.edit_form()
  guard self.host.composing_form() != Some(edit) else { return false }
  match self.form_status(edit) {
    Some(st) =>
      !st.dirty &&
      !st.secret_has_value &&
      !st.has_conflict &&
      !st.in_flight &&
      st.frozen_intent < 0
    None => true
  }
}

///|
fn SliceController::can_delete(self : SliceController) -> Bool {
  !self.shell.creating &&
  !self.stress &&
  self.can_replace_edit() &&
  self.forms.write_block() is None
}

///|
fn SliceController::show_create(
  self : SliceController,
  creating : Bool,
) -> Unit {
  self.shell.creating = creating
  self.shell.confirming = None
  self.sync_panes()
}

///|
fn SliceController::submit_shell_form(
  self : SliceController,
  form : Int32,
  label : String,
) -> Unit {
  guard form > 0 else { return }
  let rc = @runtime_abi.FormPort::submit_form(self.forms, form)
  if rc == @runtime_abi.OK && self.forms.in_flight(form) {
    self.shell.pending.insert(form)
  } else if rc != @runtime_abi.OK {
    self.shell.record_write_notice(
      "Could not submit " + label + "; check the fields",
    )
  }
}

///|
fn SliceController::confirm_delete(self : SliceController) -> Unit {
  guard self.shell.confirming is Some(id) else { return }
  self.shell.confirming = None
  self.sync_panes()
  guard self.can_delete() &&
    id == self.forms.task_of(self.edit_form()) &&
    self.feed.find(id) is Some(row) else {
    self.shell.record_interaction_notice("Task changed; deletion cancelled")
    return
  }
  let form = self.operation_form(DELETE_OP)
  if self.forms.retarget(form, row) {
    self.submit_shell_form(form, "Delete " + id)
  }
}

///|
pub fn SliceController::on_shell_action(
  self : SliceController,
  action : String,
) -> Unit {
  match action {
    "refresh_tasks" => {
      self.shell.record_read_notice("Refreshing GET /tasks...")
      self.feed.request()
    }
    "new_task" => self.show_create(true)
    "back_to_edit" => self.show_create(false)
    "submit_create" =>
      self.submit_shell_form(self.operation_form(CREATE_OP), "Create task")
    "ask_delete" =>
      if self.can_delete() &&
        self.feed.find(self.forms.task_of(self.edit_form())) is Some(row) {
        self.shell.confirming = Some(row.id)
        self.shell.record_interaction_notice("Confirm deleting " + row.id + "?")
        self.sync_panes()
      }
    "confirm_delete" => self.confirm_delete()
    "cancel_delete" => {
      self.shell.confirming = None
      self.shell.record_interaction_notice("Delete cancelled")
      self.sync_panes()
    }
    "discard_draft" => self.discard_draft()
    "retry_conflict" =>
      self.forms.bridge.refresh_conflict(
        self.forms.bridge_h(self.edit_form()),
        (self.forms.clock)(),
      )
      |> ignore
    "cancel_conflict" =>
      @runtime_abi.FormPort::resolve_conflict(self.forms, self.edit_form(), 3)
      |> ignore
    "receipt_older" => self.move_receipt(1)
    "receipt_newer" => self.move_receipt(-1)
    "copy_mcp" => self.copy_mcp()
    "toggle_theme" => self.toggle_theme()
    "filter_all" => self.set_filter("all")
    "filter_open" => self.set_filter("open")
    "filter_in_progress" => self.set_filter("in_progress")
    "filter_blocked" => self.set_filter("blocked")
    "filter_done" => self.set_filter("done")
    "replay_frozen"
    | "reconcile_frozen"
    | "mark_reconciled"
    | "abandon_frozen" => {
      let code = match action {
        "replay_frozen" => 1
        "reconcile_frozen" => 2
        "mark_reconciled" => 3
        _ => 4
      }
      if self.forms.frozen_write() is Some((intent, _)) {
        @runtime_abi.FormPort::resolve_frozen(self.forms, intent, code)
        |> ignore
      }
    }
    _ => ()
  }
}

///|
fn ShellState::next_notice(self : ShellState, text : String) -> FooterNotice {
  self.notice_seq = self.notice_seq + 1UL
  { seq: self.notice_seq, text, }
}

///|
fn ShellState::record_read_notice(self : ShellState, text : String) -> Unit {
  self.read_notice = self.next_notice(text)
}

///|
fn ShellState::record_interaction_notice(
  self : ShellState,
  text : String,
) -> Unit {
  self.interaction_notice = Some(self.next_notice(text))
}

///|
fn ShellState::record_write_notice(self : ShellState, text : String) -> Unit {
  self.write_notice = Some(self.next_notice(text))
}

///|
fn SliceController::settle_shell_forms(self : SliceController) -> Unit {
  for form in self.shell.pending.iter().collect() {
    guard self.forms.submit_result(form) is Some(result) else { continue }
    self.shell.pending.remove(form)
    self.shell.refusals.remove(form)
    match result.outcome {
      Committed(receipt) => {
        self.update_receipts()
        self.apply_write_receipt(form, result.intent_id, receipt)
      }
      Reconciled => {
        self.shell.record_write_notice("Marked the write reconciled")
        self.feed.request()
      }
      ReceiptUnavailable => {
        self.update_receipts()
        self.shell.record_write_notice("Write settled; receipt unavailable")
        self.feed.request()
      }
      Refused(reason=Abandoned, ..) =>
        self.shell.record_write_notice("Abandoned the write")
      Refused(reason~, category~, field_errors~) => {
        let text = match (reason, category) {
          (InvalidFields, _) if !field_errors.is_empty() =>
            "Server rejected the write at " +
            field_errors.map(error => error.0).join(", ")
          (RevisionConflict, _) => "Task changed on the server"
          (AccessRevoked, _) => "Access revoked"
          (_, Some(NotFound)) => "Task no longer exists"
          _ => "Server rejected the write"
        }
        self.shell.refusals[form] = {
          intent: result.intent_id,
          notice: self.shell.next_notice(text),
        }
      }
    }
  }
}

///|
fn SliceController::apply_write_receipt(
  self : SliceController,
  form : Int32,
  intent_id : UInt64,
  receipt : @runtime_bridge.BridgeReceipt,
) -> Unit {
  let label = match receipt.op_name {
    CREATE_OP => {
      let reset = self.host.composing_form() != Some(form) &&
        self.forms.reset_committed_create(form, intent_id)
      match parse_task_item(receipt.output) {
        Some(row) => {
          if reset &&
            self.can_replace_edit() &&
            self.forms.retarget(self.edit_form(), row) {
            self.select_key(row.id)
            self.show_create(false)
          }
          "Created " + row.id
        }
        None => "Created task"
      }
    }
    DELETE_OP => {
      let deleted = self.forms.task_of(form)
      if self.forms.task_of(self.edit_form()) == deleted {
        self.forms.clear(self.edit_form(), keep_draft=false) |> ignore
        self.select_key("")
      }
      self.forms.clear(form, keep_draft=false) |> ignore
      "Deleted " + deleted
    }
    _ => "Saved"
  }
  self.shell.record_write_notice(
    label + " (receipt #" + receipt.received_at_seq.to_string() + ")",
  )
}

///|
/// The backend form displayed in the detail pane.
pub fn SliceController::visible_form(self : SliceController) -> Int32 {
  if self.shell.creating {
    self.operation_form(CREATE_OP)
  } else {
    self.edit_form()
  }
}
