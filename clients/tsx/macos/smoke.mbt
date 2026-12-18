///|
let smoke_audit_marker = "desktop-audit-marker-91f3ad"

///|
fn smoke_marker(message : String) -> Unit {
  println("[taskdesk] " + message)
  @mac.host_flush_stdout()
}

///|
fn register_smoke_ops(bridge : @runtime_bridge.RuntimeBridge) -> Int32 {
  let ops = @shared.taskdesk_operations()
  for i, (contract, route) in ops {
    match contract.op_name {
      "tasks_get" =>
        ops[i] = (
          @headless.OpContract::of_spec_with_conflict_snapshot(
            @td_spec.tasks_get_spec(),
            contract_rev=@shared.CONTRACT_REV,
          ),
          route,
        )
      "tasks_update" =>
        ops[i] = (
          @headless.OpContract::of_spec_with_conflict_snapshot(
            @td_spec.tasks_update_spec(),
            contract_rev=@shared.CONTRACT_REV,
            revision_pointer="/expected_revision",
            conflict_codes=contract.conflict_codes(),
          ),
          route,
        )
      _ => ()
    }
  }
  @shared.register_taskdesk_routes(bridge, ops)
}

///|
fn Rig::smoke_create(self : Rig) -> @shared.TaskRow raise {
  let ctl = self.app.ctl
  let before = ctl.feed().rows().length()
  self.press("+ New Task")
  let form = ctl.visible_form()
  self.set_value(
    self.field_after("Title (3–120 characters)"),
    "全控件新建任务 Native",
  )
  self.set_value(self.field_after("Initial status"), "in_progress")
  self.set_value(self.field_after("Priority (1 highest, 5 lowest)"), "2")
  self.click(self.field_after("Needs human review"))
  self.set_value(
    self.field_after("Audit note (write-only)"),
    smoke_audit_marker,
  )
  self.assert_secret_hidden(smoke_audit_marker, form~) |> ignore
  self.press("Create Task (POST)")
  self.wait("the audit note to reach the create request", 15_000UL, () => {
    self.app.bridge_wire.audit_staged
  })
  smoke_marker("AUDIT_STAGED_ONLY")
  self.wait("POST /tasks to commit", 15_000UL, () => {
    ctl.feed().rows().length() > before && ctl.visible_form() == ctl.edit_form()
  })
  let created = self.row("全控件新建任务 Native")
  guard created.id == ctl.selected() &&
    created.title == "全控件新建任务 Native" &&
    created.status == "in_progress" &&
    created.priority == 2 &&
    created.needs_review else {
    fail("the created task does not carry every control's value")
  }
  let forms = ctl.forms()
  if forms
    .persistable_snapshot(form)
    .unwrap()
    .stringify()
    .contains(smoke_audit_marker) ||
    @runtime_abi.FormPort::status(forms, form).secret_has_value {
    fail("the reset create form still carries the audit note")
  }
  smoke_marker(
    "CREATED id=\{created.id} rev=\{created.revision} status=\{created.status} priority=\{created.priority}",
  )
  created
}

///|
fn Rig::smoke_validation(self : Rig) -> Unit raise {
  let ctl = self.app.ctl
  self.press("+ New Task")
  let form = ctl.visible_form()
  self.set_value(
    self.field_after("Title (3–120 characters)"),
    "Cross field refusal",
  )
  self.set_value(self.field_after("Initial status"), "done")
  self.click(self.field_after("Needs human review"))
  self.press("Create Task (POST)")
  let pointer = "/needs_review"
  self.wait("the server's cross-field 422", 15_000UL, () => {
    @runtime_abi.FormPort::status(ctl.forms(), form).field_errors is [(p, _)] &&
    p == pointer
  })
  smoke_marker("VALIDATION_422 pointers=\{pointer}")
  guard self.app.bridge_wire.review_messages.get(Post) is Some(_) else {
    fail("the server did not return the recognized review error")
  }
  self.wait("NBAX v5 published the linked review error", 5_000UL, () => {
    guard self.win.ax_bytes is Some(bytes) &&
      @host.decode_nbax_v5(bytes) is Ok(packet) else {
      return false
    }
    packet.nodes
    .iter()
    .any(node => {
      node.role is ErrorMessage &&
      node.label == "Clear Needs review before marking this task Done." &&
      node.row_index >= 0 &&
      (packet.nodes[node.row_index].flags & FLAG_INVALID) != 0U &&
      packet.nodes[node.row_index].role is CheckBox(_)
    })
  })
  let packet = self.focus_packet()
  let invalid = packet.nodes.filter(node => (node.flags & FLAG_INVALID) != 0U)
  let errors = packet.nodes.filter(node => node.role is ErrorMessage)
  smoke_marker(
    "NBAX_OK pointer=\{pointer} invalid=\{invalid.length()} error_nodes=\{errors.length()}",
  )
  self.press("Back to Edit")
}

///|
fn Rig::smoke_cross_process(
  self : Rig,
  created : @shared.TaskRow,
) -> Unit raise {
  let ctl = self.app.ctl
  self.select(created.id)
  let title = "人类草稿 Human draft"
  self.set_value(self.field_after("Title"), title)
  let baseline = self.field("/expected_revision")
  assert_true(self.status().dirty)
  let before = self.app.sse.resume_id
  smoke_marker("AWAIT_STDIO task=\{created.id} rev=\{created.revision}")
  self.wait("the independent STDIO write", 20_000UL, () => {
    self.row_by_id(created.id) is Some(row) &&
    row.updated_by == "agent-stdio" &&
    self.app.sse.resume_id != before
  })
  let remote = self.row_by_id(created.id).unwrap()
  assert_eq(self.field("/expected_revision"), baseline)
  assert_eq(self.field("/title"), title)
  assert_true(self.status().dirty)
  let seq = self.app.sse.resume_id.unwrap_or("")
  smoke_marker(
    "STDIO_SEEN rev=\{remote.revision} actor=\{remote.updated_by} seq=\{seq}",
  )

  self.press("Save Task")
  self.wait("the 409 conflict", 15_000UL, () => self.status().has_conflict)
  if ctl.forms().conflict_snapshot_pointers(self.edit_form()) is None {
    ctl.on_shell_action("retry_conflict")
    self.wait("the observed server snapshot", 15_000UL, () => {
      ctl.forms().conflict_snapshot_pointers(self.edit_form()) is Some(_)
    })
  }
  let pointers = ctl
    .forms()
    .conflict_snapshot_pointers(self.edit_form())
    .unwrap()
  for pointer in ["/title", "/status", "/priority", "/needs_review"] {
    if !pointers.contains(pointer) {
      fail("the conflict snapshot is missing \{pointer}")
    }
  }
  smoke_marker(
    "CONFLICT_SNAPSHOT rev=\{remote.revision} fields=\{pointers.length()}",
  )
  self.press("Rebase & Keep Mine")
  self.wait("the rebase", 15_000UL, () => {
    !self.status().has_conflict && !self.status().in_flight
  })
  assert_eq(self.field("/expected_revision"), remote.revision.to_string())
  assert_eq(self.field("/title"), title)
  self.press("Save Task")
  self.wait("the rebased write to commit", 15_000UL, () => {
    self.row_by_id(created.id) is Some(row) &&
    row.title == title &&
    row.revision > remote.revision
  })
  let rebased = self.row_by_id(created.id).unwrap()
  smoke_marker(
    "CONFLICT_RESOLVED rev=\{rebased.revision} title=\{rebased.title}",
  )
  self.smoke_replay(rebased)
}

///|
fn Rig::smoke_replay(self : Rig, rebased : @shared.TaskRow) -> Unit raise {
  let ctl = self.app.ctl
  self.set_value(self.field_after("Title"), "丢响应重放 Replay")
  let armed = self.admin_call(Post, "/__drop_next")
  assert_eq(armed, 200)
  smoke_marker("ARMED_DROP")
  self.press("Save Task")
  self.wait("the lost response to freeze the intent", 30_000UL, () => {
    self.status().frozen_intent >= 0
  })
  let key = self.app.bridge_wire.write_key
  assert_false(key.is_empty())
  smoke_marker("AWAIT_RESTART key=\{key} task=\{rebased.id}")
  let deadline = now_ms() + 180_000UL
  while self.admin_call(Get, "/__gate") != 200 {
    if now_ms() >= deadline {
      fail("the harness never reopened the drop proxy's gate")
    }
    let pause = now_ms() + 250UL
    while now_ms() < pause {
      self.step()
    }
  }
  smoke_marker("GATE_OPEN")
  self.wait("the change stream to reconnect", 60_000UL, () => {
    self.app.sse.is_live()
  })
  self.press("Refresh")
  self.wait("the restarted server to answer a read", 60_000UL, () => {
    self.row_by_id(rebased.id) is Some(row) &&
    row.updated_by == "agent-stdio" &&
    row.revision >= rebased.revision + 2 &&
    !ctl.feed().active()
  })
  let bumped = self.row_by_id(rebased.id).unwrap()
  smoke_marker("RESTARTED cache_rev=\{bumped.revision} by=\{bumped.updated_by}")
  let loads = ctl.feed().loads()
  let bridge = ctl.forms().bridge()
  let previous_receipt = bridge.recent_receipts().last().unwrap().1.received_at_seq
  self.press("Replay Same Key")
  self.wait("the replay to settle", 30_000UL, () => {
    self.status().frozen_intent < 0 && !self.status().in_flight
  })
  assert_eq(self.app.bridge_wire.write_key, key)
  // Retargeting the clean form to the newer row closes its bridge handle.
  // The receipt survives in the session ledger independently of that handle.
  guard bridge.recent_receipts().last() is Some((_, receipt)) &&
    receipt.op_name == @shared.EDIT_OP &&
    receipt.received_at_seq > previous_receipt &&
    receipt.output is Object(values) &&
    values.get("revision") is Some(Number(revision, ..)) else {
    fail("the replay produced no readable task receipt")
  }
  // Read the list that saw the intervening write without a replacement GET.
  assert_eq(ctl.feed().loads(), loads)
  let current = self.row_by_id(rebased.id).unwrap()
  assert_true(revision.to_int() < bumped.revision)
  assert_eq(current.revision, bumped.revision)
  smoke_marker(
    "REPLAYED key=\{key} receipt_rev=\{revision.to_int()} cache_rev=\{current.revision}",
  )
}

///|
fn run_smoke(args : Args) -> Bool raise {
  let app = App::new(args)
  defer app.dispose()
  let rig = Rig::new(args, app)
  defer rig.admin.dispose()
  smoke_marker("START")
  rig.wait("the initial GET /tasks", 15_000UL, () => {
    app.ctl.feed().rows().length() >= 3 &&
    rig.list_node().vl_total_rows == app.ctl.feed().rows().length()
  })
  smoke_marker("READY tasks=\{app.ctl.feed().rows().length()}")
  rig.wait("the SSE stream to reach Open", 15_000UL, () => app.sse.is_live())
  smoke_marker("SSE_OPEN")
  let created = rig.smoke_create()
  rig.smoke_validation()
  if args.harness {
    rig.smoke_cross_process(created)
  } else {
    smoke_marker("SKIP steps=4,5,6 reason=--harness not set")
  }
  rig.select(created.id)
  rig.press("Delete Task")
  assert_true(
    app.ctl.state_json().contains("\"confirming_delete\":\"\{created.id}\""),
  )
  rig.press("Cancel")
  assert_true(app.ctl.state_json().contains("\"confirming_delete\":\"\""))
  assert_true(rig.row_by_id(created.id) is Some(_))
  rig.press("Delete Task")
  rig.press("Confirm Delete")
  rig.wait("the task to be deleted", 20_000UL, () => {
    rig.row_by_id(created.id) is None
  })
  smoke_marker("DELETED id=\{created.id}")
  smoke_marker("TASKDESK_SMOKE_PASS")
  true
}
