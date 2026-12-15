///|
fn list_reply(items : Array[@json.Json]) -> @ob.FakeReply {
  @ob.FakeReply::ok({ "items": @json.Json::array(items) })
}

///|
fn desk_test_state(
  items~ : Array[@json.Json] = [sample_item_json(revision=3)],
  copy_to_clipboard~ : (String) -> Bool = _ => false,
) -> (DeskState, @ob.FakeTransport) {
  let state = build_state(
    base_url="http://127.0.0.1:8787",
    db_path="/tmp/taskdesk-test.db",
    server_bin="/tmp/taskdesk-server",
    token="human-alice",
    trace=false,
    copy_to_clipboard~,
  )
  let fake = @ob.FakeTransport::new()
  fake.otherwise(list_reply(items))
  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  (state, fake)
}

///|
fn deliver_reply(
  state : DeskState,
  fake : @ob.FakeTransport,
  reply : @ob.FakeReply,
) -> @ob.OpHttpRequest raise {
  let started = fake.started().length()
  fake.otherwise(reply)
  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  assert_eq(fake.started().length(), started + 1)
  guard fake.request(fake.started()[started]) is Some(request) else {
    fail("expected a request in the fake transport")
  }
  request
}

///|
fn set_edit_title(state : DeskState, title : String) -> Unit {
  ignore(
    desk_update(
      state,
      EditField(
        Text(
          pointer="/title",
          event=Edit(@engine.TextEditState::new(text=title)),
        ),
      ),
    ),
  )
}

///|
fn set_create_title(state : DeskState, title : String) -> Unit {
  ignore(
    desk_update(
      state,
      CreateField(
        Text(
          pointer="/title",
          event=Edit(@engine.TextEditState::new(text=title)),
        ),
      ),
    ),
  )
}

///|
test "AskDelete and CancelDelete never dispatch a write" {
  let (state, fake) = desk_test_state()
  let started = fake.started()
  ignore(desk_update(state, AskDelete))
  assert_true(state.confirm_delete)
  assert_true(state.status_line.contains("tsk_a"))
  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  assert_eq(fake.started(), started)

  ignore(desk_update(state, CancelDelete))
  assert_false(state.confirm_delete)
  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  assert_eq(fake.started(), started)
  assert_eq(state.driver.session().keys_issued_count(), 0)
  assert_eq(state.selected_id, "tsk_a")
}

///|
test "ConfirmDelete dispatches the selected revision and a commit closes both forms" {
  let (state, fake) = desk_test_state()
  let edit_form = state.edit_form_id
  ignore(desk_update(state, AskDelete))
  ignore(desk_update(state, ConfirmDelete))
  let delete_form = state.delete_form_id
  assert_true(state.driver.draft(delete_form) is Some(_))
  let request = deliver_reply(
    state,
    fake,
    @ob.FakeReply::ok({ "deleted_id": "tsk_a", "final_revision": 3 }),
  )
  assert_true(request.verb is Delete)
  assert_eq(request.path, "/tasks/tsk_a?expected_revision=3")
  assert_true(request.header("Idempotency-Key") is Some(_))
  assert_false(state.confirm_delete)
  assert_eq(state.selected_id, "")
  assert_eq(state.edit_form_id, 0UL)
  assert_eq(state.delete_form_id, 0UL)
  assert_true(state.driver.draft(edit_form) is None)
  assert_true(state.driver.draft(delete_form) is None)
  assert_true(state.status_line.contains("Deleted tsk_a"))
  let refresh = deliver_reply(state, fake, list_reply([]))
  assert_eq(refresh.path, "/tasks")
  assert_true(state.tasks.is_empty())
}

///|
test "Search and SetStatusFilter intersect locally" {
  let (state, fake) = desk_test_state(items=[
    sample_item_json(id="tsk_open", title="Ship desktop"),
    sample_item_json(id="tsk_done", title="Ship backend", status="done"),
    sample_item_json(id="tsk_docs", title="Write docs", status="done"),
  ])
  let visible_ids = () => {
    filter_tasks(
      state.tasks,
      state.search.edit.committed_text(),
      state.status_filter,
    ).map(task => task.id)
  }
  let started = fake.started()
  ignore(desk_update(state, SetStatusFilter("done")))
  assert_eq(visible_ids(), ["tsk_docs", "tsk_done"])

  ignore(
    desk_update(state, Search(Edit(@engine.TextEditState::new(text=" SHIP ")))),
  )
  assert_eq(visible_ids(), ["tsk_done"])
  ignore(desk_update(state, SetStatusFilter("all")))
  assert_eq(visible_ids(), ["tsk_done", "tsk_open"])
  ignore(desk_update(state, Search(Clear)))
  assert_eq(visible_ids(), ["tsk_docs", "tsk_done", "tsk_open"])

  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  assert_eq(fake.started(), started)
}

///|
test "desktop toggles are reversible and switching to create cancels delete confirmation" {
  let (state, _) = desk_test_state()
  let initial_dark = state.dark
  let initial_receipts = state.show_receipts
  ignore(desk_update(state, ToggleTheme))
  ignore(desk_update(state, ToggleReceipts))
  assert_eq(state.dark, !initial_dark)
  assert_eq(state.show_receipts, !initial_receipts)
  ignore(desk_update(state, ToggleTheme))
  ignore(desk_update(state, ToggleReceipts))
  assert_eq(state.dark, initial_dark)
  assert_eq(state.show_receipts, initial_receipts)

  ignore(desk_update(state, AskDelete))
  ignore(desk_update(state, SwitchPane(CreateTask)))
  assert_true(state.pane is CreateTask)
  assert_false(state.confirm_delete)
  ignore(desk_update(state, SwitchPane(EditTask)))
  assert_true(state.pane is EditTask)
  assert_eq(state.selected_id, "tsk_a")
}

///|
test "CopyMcpCommand reports the command even if the clipboard is unavailable" {
  let command = "'/tmp/taskdesk-server' --stdio --db '/tmp/taskdesk-test.db' --subject agent-stdio"
  for available in [true, false] {
    let copied = Ref("")
    let (state, _) = desk_test_state(copy_to_clipboard=text => {
      copied.val = text
      available
    })
    ignore(desk_update(state, CopyMcpCommand))
    assert_eq(copied.val, command)
    assert_true(state.status_line.contains(command))
  }
}

///|
test "an update receipt clears the staged audit note and leaves a refreshable draft" {
  let (state, fake) = desk_test_state()
  let form = state.edit_form_id
  set_edit_title(state, "Ship the desktop")
  ignore(
    desk_update(
      state,
      EditAudit(Edit(@engine.TextEditState::new(text="reviewed"))),
    ),
  )
  let staged = state.driver.draft(form).unwrap()
  assert_true(staged.field(AUDIT_POINTER) is Some(RawText("reviewed")))
  assert_true(staged.is_locked())
  ignore(desk_update(state, SubmitEdit))
  let request = deliver_reply(
    state,
    fake,
    @ob.FakeReply::ok(sample_item_json(title="Ship the desktop", revision=4)),
  )
  assert_true(request.verb is Patch)
  guard request.body is Some(Object(fields)) else {
    fail("expected an update request body")
  }
  assert_eq(fields.get("audit_note"), Some(@json.Json::string("reviewed")))
  assert_true(state.status_line.contains("Saved"))
  let draft = state.driver.draft(state.edit_form_id).unwrap()
  assert_eq(draft.base_revision, Some("4"))
  assert_true(draft.field(AUDIT_POINTER) is (None | Some(Absent)))
  assert_eq(state.edit_audit.edit.committed_text(), "")
  assert_false(draft.is_locked())
  assert_eq(state.tasks[0].revision, 3)

  ignore(
    deliver_reply(
      state,
      fake,
      list_reply([sample_item_json(title="Agent updated the title", revision=5)]),
    ),
  )
  let refreshed = state.driver.draft(state.edit_form_id).unwrap()
  assert_eq(refreshed.base_revision, Some("5"))
  assert_true(
    refreshed.field("/title") is Some(RawText("Agent updated the title")),
  )
}

///|
test "a create receipt selects the task without inserting it into the list" {
  let (state, fake) = desk_test_state()
  let original_tasks = state.tasks.copy()
  ignore(desk_update(state, SwitchPane(CreateTask)))
  set_create_title(state, "New desk task")
  ignore(
    desk_update(
      state,
      CreateAudit(Edit(@engine.TextEditState::new(text="creation note"))),
    ),
  )
  let created = sample_item_json(id="tsk_new", title="New desk task")
  ignore(desk_update(state, SubmitCreate))
  let request = deliver_reply(
    state,
    fake,
    @ob.FakeReply::ok(created, status=201),
  )
  assert_true(request.verb is Post)
  assert_true(state.status_line.contains("Created tsk_new"))
  assert_eq(state.selected_id, "tsk_new")
  assert_true(state.pane is EditTask)
  assert_eq(state.tasks, original_tasks)

  let reset = state.driver.draft(state.create_form_id).unwrap()
  assert_true(reset.field("/title") is Some(RawText("")))
  assert_true(reset.field(AUDIT_POINTER) is (None | Some(Absent)))
  assert_eq(state.create_audit.edit.committed_text(), "")
  assert_false(reset.is_locked())

  let refresh = deliver_reply(
    state,
    fake,
    list_reply([sample_item_json(revision=3), created]),
  )
  assert_eq(refresh.path, "/tasks")
  assert_eq(state.tasks.map(task => task.id), ["tsk_a", "tsk_new"])
}

///|
test "a revision conflict fetches the selected task while keeping the user's draft" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "My draft")
  ignore(desk_update(state, SubmitEdit))
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::revision_conflict(
        revision="4",
        code="task.revision_conflict",
        pointer="/expected_revision",
      ),
    ),
  )
  guard state.pending_conflict_intent is Some(intent_id) else {
    fail("expected a conflict tied to the submitted intent")
  }
  assert_true(state.needs_conflict_refresh)
  assert_true(state.frozen_intent() is None)
  let read = deliver_reply(
    state,
    fake,
    @ob.FakeReply::ok(sample_item_json(title="Remote title", revision=4)),
  )
  assert_true(read.verb is Get)
  assert_eq(read.path, "/tasks/tsk_a")
  assert_false(state.needs_conflict_refresh)

  let draft = state.driver.draft(state.edit_form_id).unwrap()
  let pending = draft.pending_conflict().unwrap()
  assert_eq(pending.intent_id, Some(intent_id))
  assert_eq(pending.server_snapshot.revision, Some("4"))
  assert_true(
    pending.server_snapshot.field("/title") is Some(RawText("Remote title")),
  )
  assert_true(draft.field("/title") is Some(RawText("My draft")))
  assert_eq(draft.base_revision, Some("3"))
}

///|
test "a 422 attaches field errors to the submitting form only" {
  for create in [false, true] {
    let (state, fake) = desk_test_state()
    if create {
      set_create_title(state, "New draft")
      ignore(desk_update(state, SubmitCreate))
    } else {
      set_edit_title(state, "Edited draft")
      ignore(desk_update(state, SubmitEdit))
    }
    ignore(
      deliver_reply(
        state,
        fake,
        @ob.FakeReply::field_errors(
          [
            {
              pointer: "/needs_review",
              code: "task.validation",
              message: "Still needs review",
            },
          ],
          code="task.validation",
        ),
      ),
    )
    let (shown, other) = if create {
      (state.create_errors, state.edit_errors)
    } else {
      (state.edit_errors, state.create_errors)
    }
    assert_eq(shown.pointers(), ["/needs_review"])
    guard shown.for_pointer("/needs_review") is Some(message) else {
      fail("expected an inline /needs_review error")
    }
    assert_true(message.contains("Still needs review"))
    assert_true(other.is_empty())
    assert_true(state.status_line.contains("422"))
    assert_true(state.frozen_intent() is None)
  }
}

///|
test "a definite rejection surfaces the server reason and keeps the edit" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Keep my edits")
  ignore(desk_update(state, SubmitEdit))
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::fault(
        @spec.Fault::not_found(
          code="task.not_found",
          message="Task no longer exists",
        ),
      ),
    ),
  )
  assert_eq(state.status_line, "Rejected: task.not_found")
  assert_eq(state.edit_errors.summary_lines(), ["Task no longer exists"])
  assert_true(state.frozen_intent() is None)
  assert_true(state.pending_conflict_intent is None)
  let draft = state.driver.draft(state.edit_form_id).unwrap()
  assert_true(draft.field("/title") is Some(RawText("Keep my edits")))
}

///|
test "a lost response freezes the intent and offers its replay key and reconcile reads" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  let request = deliver_reply(
    state,
    fake,
    @ob.FakeReply::Dropped(reason="reply cut"),
  )
  let intent = state.driver.session().intents
    .get(state.frozen_intent().unwrap())
    .unwrap()
  assert_true(intent.status is PendingReconcile(..))
  assert_eq(request.header("Idempotency-Key"), Some(state.last_key))
  assert_true(state.status_line.contains("replay key " + state.last_key))
  assert_true(state.status_line.contains("tasks_get, tasks_list"))
  let started = fake.started()
  state.handle_events(state.driver.pump(fake, now_ms=now_ms() + 60_000UL))
  assert_eq(fake.started(), started)
}

///|
test "a key collision exposes the frozen key without offering a revision conflict" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a reused key")
  ignore(desk_update(state, SubmitEdit))
  let request = deliver_reply(state, fake, @ob.FakeReply::digest_mismatch())
  let intent = state.driver.session().intents
    .get(state.frozen_intent().unwrap())
    .unwrap()
  assert_true(intent.status is KeyCollided)
  assert_eq(request.header("Idempotency-Key"), Some(state.last_key))
  assert_true(state.status_line.contains("already bound to other arguments"))
  assert_true(state.pending_conflict_intent is None)
  assert_false(state.needs_conflict_refresh)
}

///|
test "401 and 403 clear cached reads and surface revoked access while preserving the draft" {
  for
    fault in [
      @spec.Fault::unauthorized("Credentials expired"),
      @spec.Fault::forbidden("Write permission removed"),
    ] {
    let (state, fake) = desk_test_state()
    assert_true(state.cached("tasks_list", "all") is Some(_))
    set_edit_title(state, "Keep my draft")
    ignore(desk_update(state, SubmitEdit))
    ignore(deliver_reply(state, fake, @ob.FakeReply::fault(fault)))
    assert_true(state.cached("tasks_list", "all") is None)
    assert_true(state.frozen_intent() is None)
    assert_true(
      state.status_line.contains("access revoked; cached reads cleared"),
    )
    let draft = state.driver.draft(state.edit_form_id).unwrap()
    assert_true(draft.field("/title") is Some(RawText("Keep my draft")))
  }
}

///|
test "in-flight retries keep their key and freeze when the retry budget is exhausted" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Waiting on the same write")
  ignore(desk_update(state, SubmitEdit))
  let first = deliver_reply(
    state,
    fake,
    @ob.FakeReply::in_flight(retry_after_ms=25),
  )
  assert_true(state.status_line.contains("retrying the same key in 25ms"))
  assert_true(state.frozen_intent() is None)
  let start = now_ms()
  for round in 1UL..<=10UL {
    state.handle_events(state.driver.pump(fake, now_ms=start + round * 100UL))
    if state.frozen_intent() is Some(_) {
      break
    }
  }
  assert_true(state.frozen_intent() is Some(_))
  assert_true(state.status_line.contains("In-flight retries exhausted"))
  let started = fake.started()
  assert_true(started.length() > 2)
  for ticket in started[2:] {
    let replay = fake.request(ticket).unwrap()
    assert_eq(replay.header("Idempotency-Key"), first.header("Idempotency-Key"))
  }
  assert_eq(state.driver.session().keys_issued_count(), 1)
}

///|
test "unknown and stale settlement events leave the current conflict alone" {
  let (state, _) = desk_test_state()
  state.pending_conflict_intent = Some(1UL)
  state.needs_conflict_refresh = true
  let status = state.status_line
  let ignored : Array[@ob.SettleDecision] = [
    UnknownIntent(intent_id=2UL),
    StaleIntent(intent_id=2UL),
  ]
  for decision in ignored {
    state.settle(2UL, "tasks_update", decision, None)
    assert_eq(state.pending_conflict_intent, Some(1UL))
    assert_true(state.needs_conflict_refresh)
    assert_eq(state.status_line, status)
  }
}
