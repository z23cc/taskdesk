// Regressions for the paths that used to discard the user's work, leak a
// write-only field, or leave the form with no way out.
//
// Each test names the escape it closes: the common shape of these defects was a
// decision taken about "the form" when the question was really about *which*
// form, or about a draft the user had not agreed to throw away.

///|
/// Submit the open edit form and hand back the intent it produced.
///
/// Goes through the driver rather than `SubmitEdit` because the test needs the
/// intent id, and the message does not hand one back.
fn submit_edit_intent(state : DeskState) -> UInt64 raise {
  let (outcome, events) = state.driver.submit(
    state.edit_form_id,
    now_ms=now_ms(),
  )
  state.handle_events(events)
  guard outcome is Submitted(intent_id~) else {
    fail("the edit form did not submit")
  }
  intent_id
}

///|
/// A `TextEditState` with an open IME composition over its whole text.
fn composing_text(text : String) -> @engine.TextEditState {
  {
    text,
    anchor: text.length(),
    focus: text.length(),
    goal_x_pt: 0.0,
    affinity: Downstream,
    marked_start: 0,
    marked_len: text.length(),
    marked_clauses: [],
  }
}

///|
/// Type into the audit box exactly as the widget's own event would.
fn type_audit(state : DeskState, create : Bool, text : String) -> Unit {
  let event : DeskMsg = if create {
    CreateAudit(Edit(@engine.TextEditState::new(text~)))
  } else {
    EditAudit(Edit(@engine.TextEditState::new(text~)))
  }
  ignore(desk_update(state, event))
}

///|
/// What `/audit_note` is staged as on a form's draft.
fn staged_audit(state : DeskState, form_id : UInt64) -> @ob.FieldDraft? {
  match state.driver.draft(form_id) {
    Some(draft) => draft.field(AUDIT_POINTER)
    None => None
  }
}

// -- P0-2: the write-only note must never outlive the draft it belonged to ----

///|
test "Reload from Server clears the audit note it is discarding the draft with" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "My draft")
  type_audit(state, false, "secret justification")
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
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::ok(sample_item_json(title="Remote title", revision=4)),
    ),
  )
  assert_true(
    state.driver.draft(state.edit_form_id).unwrap().pending_conflict()
    is Some(_),
  )
  ignore(desk_update(state, ConflictReload))
  // `/audit_note` is write-only, so no server snapshot carries it and
  // `ReloadFromServer` could not have replaced it: the note survived every
  // field around it being thrown away, and the next save would have sent it.
  assert_eq(state.edit_audit.edit.committed_text(), "")
  assert_true(staged_audit(state, state.edit_form_id) is (None | Some(Absent)))
  // And the box agrees with the draft: the form is clean, on the server's row.
  let draft = state.driver.draft(state.edit_form_id).unwrap()
  assert_eq(draft.base_revision, Some("4"))
  assert_false(draft.is_locked())
  assert_true(draft.pending_conflict() is None)
}

///|
test "a late settlement never clears the audit box of a form it does not own" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Edit of A")
  type_audit(state, false, "note for the first save")
  let first_intent = submit_edit_intent(state)
  let first_form = state.edit_form_id
  // The save commits, which reopens the form clean on the receipt.
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::ok(sample_item_json(title="Edit of A", revision=4)),
    ),
  )
  let second_form = state.edit_form_id
  assert_true(second_form != first_form)
  assert_eq(state.edit_audit.edit.committed_text(), "")
  // The user starts a new note on the reopened form.
  type_audit(state, false, "note for the next save")
  // Now a late duplicate settlement for the *first* intent arrives. It is about
  // a form that no longer exists, so it must not reach into the one on screen:
  // clearing that box while leaving the staged value behind it would show an
  // empty note that the next save would still send.
  state.settle(
    first_intent,
    "tasks_update",
    Committed(received_at_seq=9UL),
    None,
  )
  assert_eq(state.edit_audit.edit.committed_text(), "note for the next save")
  assert_true(
    staged_audit(state, second_form) is Some(RawText("note for the next save")),
  )
  assert_eq(state.edit_form_id, second_form)
}

///|
test "an in-flight save holds the form until it settles" {
  let (state, fake) = desk_test_state(items=[
    sample_item_json(id="tsk_a", revision=3),
    sample_item_json(id="tsk_b", revision=1),
  ])
  set_edit_title(state, "Edit of A")
  ignore(desk_update(state, SubmitEdit))
  // The draft stays dirty until a receipt re-baselines it, so the work is still
  // unsaved and switching away would discard a write that is on the wire.
  ignore(desk_update(state, SelectTask("tsk_b")))
  assert_eq(state.selected_id, "tsk_a")
  assert_true(state.status_line.contains("unsaved edits"))
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::ok(sample_item_json(title="Edit of A", revision=4)),
    ),
  )
  // Once it has landed the draft is clean and the user can move on.
  ignore(desk_update(state, SelectTask("tsk_b")))
  assert_eq(state.selected_id, "tsk_b")
}

// -- P1-5: the reconcile lock must not be escapable ---------------------------

///|
test "a frozen intent is only released by its own settlement" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  guard state.frozen is Some(record) else { fail("nothing froze") }
  // Any later settlement used to clear the record while `op_binding` still held
  // the key, which unlocked the form and let the next submit mint a second key
  // for a write that may already have landed.
  for
    decision in (
      [
        Committed(received_at_seq=42UL),
        AccessRevoked,
        Rejected(code="task.not_found"),
        RevisionConflict(intent_id=999UL, conflict_edit_gen=1UL),
      ] : Array[@ob.SettleDecision]) {
    state.settle(999UL, "tasks_update", decision, None)
    assert_eq(state.frozen_intent(), Some(record.intent_id))
  }
  // Its own commit does release it.
  state.settle(
    record.intent_id,
    "tasks_update",
    Committed(received_at_seq=43UL),
    None,
  )
  assert_true(state.frozen is None)
}

///|
test "switching task is refused while a frozen write owns the form" {
  let (state, fake) = desk_test_state(items=[
    sample_item_json(id="tsk_a", revision=3),
    sample_item_json(id="tsk_b", revision=1),
  ])
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  let frozen_form = state.edit_form_id
  assert_true(state.edit_is_frozen())
  ignore(desk_update(state, SelectTask("tsk_b")))
  // The form the frozen key was minted from is still the one on screen.
  assert_eq(state.edit_form_id, frozen_form)
  assert_eq(state.selected_id, "tsk_a")
  assert_true(state.status_line.contains("frozen"))
  // The freeze is reported ahead of the dirty draft, because it is the reason
  // the user cannot simply save and move on.
  ignore(desk_update(state, AbandonFrozen))
  assert_true(state.frozen is None)
  assert_false(state.edit_is_frozen())
}

///|
test "creating a task is not a way out of a frozen edit form" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  let frozen_form = state.edit_form_id
  // `+ New Task` -> create -> the receipt used to reopen the edit form on the
  // new task, closing the frozen one behind the user's back. This path is not
  // on the review's list and is the same escape by another route.
  ignore(desk_update(state, SwitchPane(CreateTask)))
  set_create_title(state, "A brand new task")
  ignore(desk_update(state, SubmitCreate))
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::ok(sample_item_json(id="tsk_new"), status=201),
    ),
  )
  assert_eq(state.edit_form_id, frozen_form)
  assert_eq(state.selected_id, "tsk_a")
  assert_true(state.frozen is Some(_))
}

// -- P1-6: both freeze reasons need an exit that closes them ------------------

///|
test "Mark Reconciled closes an unknown outcome out and unlocks the form" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  guard state.frozen is Some(record) else { fail("nothing froze") }
  // `Reconcile (GET)` only reads. Without a way to then say "I have seen it"
  // the recovery area never closed and the form stayed locked for good.
  ignore(desk_update(state, MarkReconciledFrozen))
  assert_true(state.frozen is None)
  let intent = state.driver.session().intents.get(record.intent_id).unwrap()
  assert_true(intent.status is Succeeded)
  // The form works again: a fresh submit is admitted rather than blocked.
  set_edit_title(state, "An edit after reconciling")
  assert_true(
    state.submit_form(state.edit_form_id, state.edit_plans, "tasks_update"),
  )
}

///|
test "a key collision refuses replay and offers the reads instead" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a reused key")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::digest_mismatch()))
  guard state.frozen is Some(record) else {
    fail("the key collision did not freeze")
  }
  assert_true(record.kind is KeyCollision)
  // Replaying a collided key can only be refused again for the same reason, so
  // the button is not offered and the guard behind it does not dispatch.
  let started = fake.started().length()
  ignore(desk_update(state, ReplayFrozen))
  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  assert_eq(fake.started().length(), started)
  assert_true(state.status_line.contains("bound to other arguments"))
  assert_eq(state.frozen_intent(), Some(record.intent_id))
  // Mark Reconciled is legal from `KeyCollided` and does close it.
  ignore(desk_update(state, MarkReconciledFrozen))
  assert_true(state.frozen is None)
}

///|
test "the frozen record keeps its own key when a later write settles" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  guard state.frozen is Some(record) else { fail("nothing froze") }
  let frozen_key = record.key
  assert_true(frozen_key != "")
  // A refresh settling behind the banner moves `last_key`; the banner must keep
  // naming the key that is actually frozen.
  ignore(desk_update(state, SwitchPane(CreateTask)))
  set_create_title(state, "Another write")
  ignore(desk_update(state, SubmitCreate))
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::ok(sample_item_json(id="tsk_other"), status=201),
    ),
  )
  assert_true(state.last_key != frozen_key)
  assert_eq(state.frozen.unwrap().key, frozen_key)
}

// -- P1-9: a 409 must reach the right place ----------------------------------

///|
test "a delete refused on the revision does not hang a conflict off the edit form" {
  let (state, fake) = desk_test_state()
  ignore(desk_update(state, AskDelete))
  ignore(desk_update(state, ConfirmDelete))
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
  // A delete has no fields, so the edit form must not be asked to resolve it:
  // `PendingConflictUnresolved` would then block saving a draft whose own
  // submission never happened.
  let draft = state.driver.draft(state.edit_form_id).unwrap()
  assert_true(draft.pending_conflict() is None)
  assert_true(state.pending_conflict_intent is None)
  assert_false(state.needs_conflict_refresh)
  assert_false(state.confirm_delete)
  assert_eq(state.delete_form_id, 0UL)
  assert_true(state.status_line.contains("Delete rejected (409)"))
  // The form is still saveable.
  set_edit_title(state, "Still editable")
  assert_true(
    state.submit_form(state.edit_form_id, state.edit_plans, "tasks_update"),
  )
}

///|
test "a failed conflict read leaves a retry rather than four dead buttons" {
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
  // The follow-up `tasks_get` fails, so no snapshot arrives and both
  // resolutions stay disabled.
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="read cut")))
  assert_true(
    state.needs_conflict_refresh || state.pending_conflict_intent is Some(_),
  )
  // Retry re-arms the read and asks again.
  let started = fake.started().length()
  ignore(desk_update(state, ConflictRetryRefresh))
  assert_true(state.needs_conflict_refresh)
  state.handle_events(state.driver.pump(fake, now_ms=now_ms()))
  assert_true(fake.started().length() > started)
}

///|
test "Cancel Conflict dismisses the banner and keeps the draft" {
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
  ignore(
    deliver_reply(
      state,
      fake,
      @ob.FakeReply::ok(sample_item_json(title="Remote title", revision=4)),
    ),
  )
  ignore(desk_update(state, ConflictCancel))
  let draft = state.driver.draft(state.edit_form_id).unwrap()
  assert_true(draft.pending_conflict() is None)
  assert_true(draft.field("/title") is Some(RawText("My draft")))
  assert_true(state.pending_conflict_intent is None)
}

// -- P1-4: a remote delete must not take an unsaved draft with it -------------

///|
test "a remote delete of the selected task keeps a dirty draft and says so" {
  let (state, fake) = desk_test_state(items=[
    sample_item_json(id="tsk_a", revision=3),
    sample_item_json(id="tsk_b", revision=1),
  ])
  let form = state.edit_form_id
  set_edit_title(state, "半写完的草稿")
  assert_true(state.driver.draft(form).unwrap().is_locked())
  // An agent deletes tsk_a; the change stream asks for a refresh, which is what
  // `RefreshList` stands in for here.
  ignore(desk_update(state, RefreshList))
  ignore(
    deliver_reply(
      state,
      fake,
      list_reply([sample_item_json(id="tsk_b", revision=1)]),
    ),
  )
  assert_eq(state.edit_form_id, form)
  assert_eq(state.selected_id, "tsk_a")
  assert_true(
    state.driver.draft(form).unwrap().field("/title")
    is Some(RawText("半写完的草稿")),
  )
  assert_true(state.selected_orphaned)
  assert_true(state.status_line.contains("deleted remotely"))
}

///|
test "a remote delete of a clean selection follows the list" {
  let (state, fake) = desk_test_state(items=[
    sample_item_json(id="tsk_a", revision=3),
    sample_item_json(id="tsk_b", revision=1),
  ])
  // Nothing typed, so there is nothing to protect and the list wins.
  ignore(desk_update(state, RefreshList))
  ignore(
    deliver_reply(
      state,
      fake,
      list_reply([sample_item_json(id="tsk_b", revision=1)]),
    ),
  )
  assert_eq(state.selected_id, "tsk_b")
  assert_false(state.selected_orphaned)
}

///|
test "an empty list keeps a dirty draft open instead of closing the form" {
  let (state, fake) = desk_test_state()
  let form = state.edit_form_id
  set_edit_title(state, "Unsaved work")
  ignore(desk_update(state, RefreshList))
  ignore(deliver_reply(state, fake, list_reply([])))
  assert_eq(state.edit_form_id, form)
  assert_true(state.selected_orphaned)
  assert_true(
    state.driver.draft(form).unwrap().field("/title")
    is Some(RawText("Unsaved work")),
  )
}

// -- P1-7: the audit slot behaves like a bound control -------------------------

///|
test "touching the audit box without typing does not mark the draft dirty" {
  let (state, _) = desk_test_state()
  let form = state.edit_form_id
  assert_false(state.driver.draft(form).unwrap().is_locked())
  // A click, a caret move and a focus change all arrive as `Edit` with the same
  // committed text. Treating each as an edit marked the draft dirty, and a dirty
  // draft refuses every later remote refresh -- so clicking this one box
  // silently stopped the window syncing.
  for _ in 0..<3 {
    type_audit(state, false, "")
  }
  assert_false(state.driver.draft(form).unwrap().is_locked())
  assert_true(staged_audit(state, form) is (None | Some(Absent)))
  // Typing really does mark it dirty.
  type_audit(state, false, "a note")
  assert_true(state.driver.draft(form).unwrap().is_locked())
}

///|
test "an IME composition in the audit box is reported as a composition" {
  let (state, _) = desk_test_state()
  let form = state.edit_form_id
  // Marked text open: the draft has to know it is mid-composition, or the submit
  // gate lets a half-composed note through.
  ignore(desk_update(state, EditAudit(Edit(composing_text("ni")))))
  let composing = state.driver.draft(form).unwrap()
  assert_true(composing.is_composing())
  assert_true(composing.composing_pointers().contains(AUDIT_POINTER))
  // Committing closes it and leaves the text staged.
  ignore(
    desk_update(state, EditAudit(Edit(@engine.TextEditState::new(text="你")))),
  )
  let committed = state.driver.draft(form).unwrap()
  assert_false(committed.is_composing())
  assert_true(committed.field(AUDIT_POINTER) is Some(RawText("你")))
}

///|
test "a cancelled composition leaves nothing staged" {
  let (state, _) = desk_test_state()
  let form = state.edit_form_id
  ignore(desk_update(state, EditAudit(Edit(composing_text("ni")))))
  assert_true(state.driver.draft(form).unwrap().is_composing())
  // Back to the empty text the composition opened on: a cancel, not a commit,
  // and the candidate text must not be left staged as a value.
  ignore(
    desk_update(state, EditAudit(Edit(@engine.TextEditState::new(text="")))),
  )
  let draft = state.driver.draft(form).unwrap()
  assert_false(draft.is_composing())
  assert_true(draft.field(AUDIT_POINTER) is (None | Some(Absent)))
}

///|
test "editing the audit box clears the error the server attached to it" {
  let (state, _) = desk_test_state()
  state.edit_errors = @ob.FieldErrors::of_field_errors(
    [{ pointer: AUDIT_POINTER, code: "task.validation", message: "Too long", }],
    known=rendered_pointers(state.edit_plans),
  )
  assert_false(state.edit_errors.is_empty())
  // A caret move must not clear it; a real edit must.
  type_audit(state, false, "")
  assert_false(state.edit_errors.is_empty())
  type_audit(state, false, "shorter")
  assert_true(state.edit_errors.is_empty())
}

// -- the exit the dirty-draft gate needs --------------------------------------

///|
test "Discard Draft releases a dirty form so the user can switch task" {
  let (state, _) = desk_test_state(items=[
    sample_item_json(id="tsk_a", revision=3),
    sample_item_json(id="tsk_b", revision=1),
  ])
  set_edit_title(state, "Unsaved work")
  type_audit(state, false, "a note to go with it")
  ignore(desk_update(state, SelectTask("tsk_b")))
  assert_eq(state.selected_id, "tsk_a")
  assert_true(state.status_line.contains("Discard Draft"))
  // Protecting a dirty draft is only safe if there is a way to say "done with
  // it": otherwise a draft that cannot be saved locks the whole window.
  ignore(desk_update(state, DiscardDraft))
  let fresh = state.driver.draft(state.edit_form_id).unwrap()
  assert_false(fresh.is_locked())
  assert_true(fresh.field("/title") is Some(RawText("Draft the plan")))
  assert_eq(state.edit_audit.edit.committed_text(), "")
  ignore(desk_update(state, SelectTask("tsk_b")))
  assert_eq(state.selected_id, "tsk_b")
}

///|
test "Discard Draft closes the form when the orphaned task was the last one" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Unsaved work")
  ignore(desk_update(state, RefreshList))
  ignore(deliver_reply(state, fake, list_reply([])))
  assert_true(state.selected_orphaned)
  // There is no card left to click, so Discard is the only exit on screen.
  ignore(desk_update(state, DiscardDraft))
  assert_false(state.selected_orphaned)
  assert_eq(state.edit_form_id, 0UL)
  assert_eq(state.selected_id, "")
}

///|
test "Discard Draft refuses to strand a frozen write" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  let frozen_form = state.edit_form_id
  ignore(desk_update(state, DiscardDraft))
  // The frozen key's recovery depends on this form instance, so discarding it
  // would leave the intent with no replay, reconcile or abandon route at all.
  assert_eq(state.edit_form_id, frozen_form)
  assert_true(state.frozen is Some(_))
  ignore(desk_update(state, AbandonFrozen))
  ignore(desk_update(state, DiscardDraft))
  assert_false(state.driver.draft(state.edit_form_id).unwrap().is_locked())
}

///|
test "an orphaned task that comes back stops being an orphan" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Unsaved work")
  ignore(desk_update(state, RefreshList))
  ignore(deliver_reply(state, fake, list_reply([])))
  assert_true(state.selected_orphaned)
  // The list that reported it gone may simply have been behind.
  ignore(desk_update(state, RefreshList))
  ignore(deliver_reply(state, fake, list_reply([sample_item_json(revision=3)])))
  assert_false(state.selected_orphaned)
  assert_true(
    state.driver.draft(state.edit_form_id).unwrap().field("/title")
    is Some(RawText("Unsaved work")),
  )
}
