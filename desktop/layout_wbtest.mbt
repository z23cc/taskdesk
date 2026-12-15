// Layout and accessibility assertions made against a real `Runtime` frame.
//
// Everything here is a property of the laid-out scene rather than of the element
// tree, because the defects these cover -- buttons past the sidebar's edge, a
// pane that clips but does not scroll, a field that publishes its error twice --
// are all invisible in the builder calls and only appear once the engine has
// measured and placed the nodes.

///|
/// Render one frame of the real window at the given size.
///
/// The state's own height is set to match, because the view reads it to size the
/// scrolling panes -- rendering a 480pt window around a state that still thinks
/// it is 720pt tall would measure a layout the app never produces.
fn rendered_window(
  state : DeskState,
  w~ : Float = 1120.0,
  h~ : Float = 720.0,
) -> (@element.Runtime[DeskState, DeskMsg], @element.AxSnapshot) raise {
  ignore(desk_update(state, Viewport(h.to_int(), 1.0)))
  state.h_px = h.to_int()
  let app : @element.App[DeskState, DeskMsg] = {
    update: desk_update,
    view: desk_view,
    on_host: _ => None,
  }
  let runtime = @element.Runtime::new(app, state, w, h, 1.0)
  runtime.set_ax_capture(true)
  runtime.set_shell_caps(@element.shell_cap_nbax_v5)
  let shaper = @engine.DeterministicMetricsShaper::new()
  ignore(runtime.frame([], 1UL, shaper, _ => Accepted))
  guard runtime.capture_ax_snapshot() is Some(snapshot) else {
    fail("NBAX published no snapshot")
  }
  (runtime, snapshot)
}

///|
/// A state holding `count` tasks, enough to make both panes overflow.
fn crowded_state(count : Int32) -> DeskState {
  let items : Array[@json.Json] = []
  for i in 0..<count {
    items.push(
      sample_item_json(
        id="tsk_\{i}",
        title="Task number \{i} with a title long enough to wrap onto a second line",
        revision=i + 1,
      ),
    )
  }
  let (state, _) = desk_test_state(items~)
  state
}

///|
/// Every node whose role is `Button` and whose label matches one of the filters.
fn filter_button_rects(
  snapshot : @element.AxSnapshot,
) -> Array[(String, @nb.Rect)] {
  let labels = status_filters().map(entry => entry.0)
  let found : Array[(String, @nb.Rect)] = []
  for node in snapshot.nodes {
    if labels.contains(node.label) {
      found.push((node.label, node.rect))
    }
  }
  found
}

///|
test "every status filter is laid out inside the sidebar" {
  let state = crowded_state(12)
  let (_, snapshot) = rendered_window(state)
  let rects = filter_button_rects(snapshot)
  // All five, or the test is asserting nothing.
  assert_eq(rects.length(), status_filters().length())
  // Window padding 16 + sidebar width 284 = the sidebar's right edge.
  let sidebar_right : Float = 16.0 + 284.0
  for entry in rects {
    let (label, rect) = entry
    let right = rect.x + rect.w
    if right > sidebar_right {
      fail(
        "filter \{label} reaches x=\{right}, past the sidebar's right edge at \{sidebar_right}",
      )
    }
  }
  // And the five are on more than one line: a single row that merely *fitted*
  // would mean the buttons had been shrunk to illegibility instead of wrapped.
  let tops : Array[Float] = []
  for entry in rects {
    if !tops.contains(entry.1.y) {
      tops.push(entry.1.y)
    }
  }
  assert_eq(tops.length(), 2)
}

///|
/// Whether the engine exports a plain scroll anchor for `key`, which it does
/// only for a node that clips *and* whose content is larger than its box.
fn scrolls_at(
  runtime : @element.Runtime[DeskState, DeskMsg],
  key : UInt64,
) -> Bool {
  for anchor in runtime.scene().export_ui_slice().scrolls {
    if anchor is PlainScroll(k, _, _) && k == key {
      return true
    }
  }
  false
}

///|
test "the task list becomes a real scroll container once the cards overflow" {
  let state = crowded_state(12)
  let (runtime, _) = rendered_window(state)
  if !scrolls_at(runtime, SIDEBAR_LIST_KEY) {
    fail(
      "the task list clips but does not scroll: 12 cards were shrunk to fit instead of overflowing",
    )
  }
}

///|
test "a short list needs no scrolling" {
  // The flip side of the assertion above: `PlainScroll` is exported on content
  // overflow, so one card must not produce one. Without this the test above
  // would still pass if every clipping node were reported unconditionally --
  // and it caught a real defect, a 262pt card inside a 252pt column, which made
  // the list scroll sideways over nothing.
  let state = crowded_state(1)
  let (runtime, _) = rendered_window(state)
  assert_false(scrolls_at(runtime, SIDEBAR_LIST_KEY))
}

///|
test "the detail column scrolls rather than running off a short window" {
  let state = crowded_state(12)
  // Everything the detail column can stack at once: the form, the recovery
  // area and the receipts drawer. In a 520pt window this is taller than the
  // pane, which is exactly the case where the bottom used to be unreachable.
  state.show_receipts = true
  state.frozen = Some({
    intent_id: 7UL,
    kind: OutcomeUnknown,
    key: "desk-1",
    form_id: state.edit_form_id,
    op: "tasks_update",
  })
  let (runtime, _) = rendered_window(state, h=520.0)
  if !scrolls_at(runtime, DETAIL_SCROLL_KEY) {
    fail("the detail column clips but does not scroll in a 520pt window")
  }
  // And the pane itself stays inside the window instead of growing past it.
  let (tall_runtime, _) = rendered_window(crowded_state(12), h=720.0)
  assert_false(scrolls_at(tall_runtime, DETAIL_SCROLL_KEY))
}

///|
test "a rejected audit note publishes exactly one ErrorMessage and one invalid control" {
  let (state, _) = desk_test_state()
  // `/audit_note` is rendered by our own custom widget, and `render.mbt` appends
  // `ctx.error_node()` after whatever that widget returns -- so a widget that
  // also renders the error produces two nodes for one field and a screen reader
  // reads the rejection twice. The checkbox in E2E step 3 is a bound control and
  // cannot catch this.
  state.edit_errors = @ob.FieldErrors::of_field_errors(
    [
      {
        pointer: AUDIT_POINTER,
        code: "task.validation",
        message: "Audit note is too long",
      },
    ],
    known=rendered_pointers(state.edit_plans),
  )
  let (runtime, snapshot) = rendered_window(state)
  let errors = snapshot.nodes.filter(node => {
    node.role is ErrorMessage &&
    (
      node.label.contains("Audit note is too long") ||
      node.value.contains("Audit note is too long")
    )
  })
  assert_eq(errors.length(), 1)
  // The invalid bit still has to be published, and on the control itself.
  assert_eq(runtime.ax_invalid_ids(snapshot).length(), 1)
}

///|
test "a clean form publishes no ErrorMessage at all" {
  let (state, _) = desk_test_state()
  let (runtime, snapshot) = rendered_window(state)
  assert_eq(
    snapshot.nodes.filter(node => node.role is ErrorMessage).length(),
    0,
  )
  assert_eq(runtime.ax_invalid_ids(snapshot).length(), 0)
}

///|
/// Labels of every button NBAX published.
fn button_labels(snapshot : @element.AxSnapshot) -> Array[String] {
  let found : Array[String] = []
  for node in snapshot.nodes {
    if node.pressable && node.label != "" {
      found.push(node.label)
    }
  }
  found
}

///|
test "a conflict whose read failed renders a retry rather than two dead buttons" {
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
  // The follow-up read is cut, so no snapshot ever reaches the banner.
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="read cut")))
  let (_, snapshot) = rendered_window(state)
  let labels = button_labels(snapshot)
  // Asserted on the rendered tree, not on the state: the buttons live inside
  // `if draft.pending_conflict() is Some(..)`, so a banner that is never
  // rendered would make the state-level test above prove nothing.
  if !labels.contains("Retry Refresh") {
    fail(
      "no Retry Refresh button is on screen; labels were \{labels.join(", ")}",
    )
  }
  assert_true(labels.contains("Cancel Conflict"))
  assert_false(labels.contains("Reload from Server"))
  assert_false(labels.contains("Keep Local Draft"))
}

///|
test "a conflict with a snapshot renders both resolutions" {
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
  let labels = button_labels(rendered_window(state).1)
  assert_true(labels.contains("Reload from Server"))
  assert_true(labels.contains("Keep Local Draft"))
  assert_false(labels.contains("Retry Refresh"))
}

///|
test "a dirty draft always offers a way to discard it" {
  let (state, _) = desk_test_state()
  assert_false(
    button_labels(rendered_window(state).1).contains("Discard Draft"),
  )
  set_edit_title(state, "Unsaved work")
  // Without this button a dirty draft that cannot be saved locks the window:
  // every card click is refused and Save and Delete are disabled.
  assert_true(button_labels(rendered_window(state).1).contains("Discard Draft"))
}

///|
test "both freeze reasons render the buttons that can actually clear them" {
  let (state, fake) = desk_test_state()
  set_edit_title(state, "Write with a cut reply")
  ignore(desk_update(state, SubmitEdit))
  ignore(deliver_reply(state, fake, @ob.FakeReply::Dropped(reason="reply cut")))
  let unknown = button_labels(rendered_window(state).1)
  assert_true(unknown.contains("Replay Same Key"))
  assert_true(unknown.contains("Mark Reconciled"))
  assert_true(unknown.contains("Abandon"))

  let (collided, fake2) = desk_test_state()
  set_edit_title(collided, "Write with a reused key")
  ignore(desk_update(collided, SubmitEdit))
  ignore(deliver_reply(collided, fake2, @ob.FakeReply::digest_mismatch()))
  let collision = button_labels(rendered_window(collided).1)
  // Replaying a collided key is refused for the same reason every time, so the
  // button is not offered at all.
  assert_false(collision.contains("Replay Same Key"))
  assert_true(collision.contains("Mark Reconciled"))
  assert_true(collision.contains("Reconcile (GET)"))
  assert_true(collision.contains("Abandon"))
}
