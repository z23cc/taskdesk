// The window. Every control is keyed, so NBAX v5 publishes a stable tree and
// the accessibility bits (`ax_invalid`, `ErrorMessage`) stay attached to the
// field they belong to.

///|
/// White on `theme.bg_selected`, the one pairing that stays readable in both
/// the light and the dark theme.
/// Keys of the two scroll containers, so a test can ask the scene whether the
/// engine really treats them as scrollable.
const SIDEBAR_LIST_KEY : UInt64 = 7001UL

///|
const DETAIL_SCROLL_KEY : UInt64 = 7002UL

///|
/// Filters per row in the sidebar. Five buttons do not fit on one 264pt row.
const FILTERS_PER_ROW : Int32 = 3

///|
/// Height of the window's own chrome above and below the two columns: 16pt of
/// padding top and bottom, the title row, the divider, the status line and the
/// three 12pt gaps between them.
const CHROME_H_PT : Float = 125.0

///|
/// Usable height for the body row, in points.
///
/// A flex item's percentage height does not clamp it to its parent in this
/// engine -- the column simply grew to fit twelve cards and ran 860pt past the
/// bottom of the window -- so the panes are given an explicit height computed
/// from the live viewport instead.
fn body_height_pt(state : DeskState) -> Float {
  let scale = if state.scale > 0.0 { state.scale } else { 1.0 }
  let window_h = Float::from_int(state.h_px) / scale
  let usable = window_h - CHROME_H_PT
  if usable < 120.0 {
    120.0
  } else {
    usable
  }
}

///|
fn on_selected_text() -> @nb.Color {
  @nb.Color::rgb(255, 255, 255)
}

///|
/// A pale ice blue for secondary text on a selected row.
fn on_selected_subtle() -> @nb.Color {
  @nb.Color::rgb(219, 234, 254)
}

///|
fn selected_border() -> @nb.Color {
  @nb.Color::rgb(147, 197, 253)
}

///|
fn pill(
  text : String,
  theme : @base.Theme,
  accent~ : Bool = false,
) -> @element.Element[DeskMsg] {
  @element.div()
  .padding_xy(8.0, 3.0)
  .radius(6.0)
  .bg(if accent { theme.bg_selected } else { theme.bg_elevated })
  .border(1.0, if accent { theme.bg_selected } else { theme.border })
  .child(
    @element.text(
      text,
      size_pt=theme.label_size_pt,
      color=if accent { on_selected_text() } else { theme.text_primary },
      wrap=false,
    ),
  )
}

///|
/// The write-only audit slot.
///
/// A per-field escape hatch: the control is ours, bound to `ctx.input_key` so
/// NBAX v5 still labels it and still carries its error node, while the text
/// itself is held in application state. It never reaches `FormViewState`, and
/// the draft only ever receives it as a staged write-only field, so
/// `persistable_snapshot()` cannot carry it.
/// The input is built here rather than taken from `@base.text_input_view`.
///
/// `render.mbt` already appends `ctx.error_node()` after whatever a custom
/// widget returns, and `text_input_view` publishes an error node of its own
/// whenever `error` is non-empty -- so passing the error through produced *two*
/// `ErrorMessage` nodes for one field, and a screen reader announced the
/// rejection twice. Dropping `error` removes the duplicate but also drops the
/// `ax_invalid` bit, which `text_input_view` only sets when it has an error to
/// show; and the bit has to land on the node keyed `input_key`, which is the
/// inner field, not the column the helper returns.
///
/// So the field is assembled directly, which is also what the framework does for
/// its own `Toggle` branch: mark the keyed control invalid, and let the single
/// error node the caller appends own the message.
fn audit_slot(
  ctx : @ob.NativeFieldCtx[DeskMsg],
  model : @base.TextInputModel,
  lift : (@base.TextInputEvent) -> DeskMsg,
) -> @element.Element[DeskMsg] {
  let chars = match ctx.value {
    RawText(text) => text.length()
    _ => 0
  }
  let theme = ctx.theme
  let label = "\{ctx.label} [\{chars} chars, never stored]"
  let border_c = if ctx.invalid { theme.border_error } else { theme.border }
  let field = @element.text_input(
      model.edit.edit,
      es => lift(Edit(es)),
      size_pt=theme.font_size_pt,
      color=theme.text_primary,
      overlay_style=theme.overlay_style,
      on_submit=s => lift(Submit(s)),
    )
    .key(ctx.input_key)
    .flex_grow(1.0)
    .h_pt(34.0)
    .padding(theme.padding_pt)
    .radius(theme.radius_pt)
    .bg(theme.bg_input)
    .border(1.0, border_c)
    .focus_outline(2.0, theme.focus_ring, offset_pt=2.0)
    .ax_label(label)
    .ax_invalid(ctx.invalid)
  @element.div()
  .col()
  .w_pt(460.0)
  .gap(4.0)
  .child(
    @element.text(
      label,
      size_pt=theme.label_size_pt,
      color=theme.text_muted,
      wrap=false,
    )
    .flex_shrink(0.0)
    .overflow(Clip),
  )
  .child(@element.div().row().w(Pct(100.0)).gap(6.0).child(field))
}

///|
fn task_card(
  task : TaskSummary,
  selected : Bool,
  theme : @base.Theme,
  idx : Int32,
) -> @element.Element[DeskMsg] {
  let primary = if selected { on_selected_text() } else { theme.text_primary }
  let subtle = if selected { on_selected_subtle() } else { theme.text_muted }
  let id_color = if selected { on_selected_subtle() } else { theme.accent }
  @element.div()
  .key(4000UL + idx.to_uint64())
  .col()
  // Percentage rather than a fixed 262pt: a card one point wider than its
  // column makes the list scroll *sideways*, which reads as a scrollable list
  // while hiding nothing worth scrolling to.
  .w(Pct(100.0))
  .flex_shrink(0.0)
  .padding(10.0)
  .gap(4.0)
  .radius(8.0)
  .bg(if selected { theme.bg_selected } else { theme.bg_elevated })
  .border(1.0, if selected { selected_border() } else { theme.border })
  .on_click(SelectTask(task.id))
  .child(
    @base.row(
      [
        @element.text(
          task.id,
          size_pt=theme.label_size_pt,
          color=id_color,
          wrap=false,
        ),
        @base.spacer(),
        @element.text(
          "P\{task.priority} · r\{task.revision}",
          size_pt=theme.label_size_pt,
          color=subtle,
          wrap=false,
        ),
      ],
      gap=6.0,
    ),
  )
  .child(
    @element.text(
      task.title,
      size_pt=theme.font_size_pt,
      color=primary,
      wrap=true,
    ),
  )
  .child(
    @base.row(
      [
        @element.text(
          task.status,
          size_pt=theme.label_size_pt,
          color=subtle,
          wrap=false,
        ),
        @base.spacer(),
        @element.text(
          if task.needs_review {
            "needs review · \{task.updated_by}"
          } else {
            task.updated_by
          },
          size_pt=theme.label_size_pt,
          color=subtle,
          wrap=false,
        ),
      ],
      gap=6.0,
    ),
  )
}

///|
fn receipts_drawer(
  state : DeskState,
  theme : @base.Theme,
) -> @element.Element[DeskMsg] {
  let session = state.driver.session()
  let records = session.receipts.records_for(session.identity)
  let rows : Array[@element.Element[DeskMsg]] = [
    @base.row(
      [
        @base.button(
          if state.show_receipts {
            "Receipts (\{records.length()}) ▾"
          } else {
            "Receipts (\{records.length()}) ▸"
          },
          ToggleReceipts,
          theme,
          3001UL,
        ),
      ],
      gap=8.0,
    ),
  ]
  if state.show_receipts {
    if records.is_empty() {
      rows.push(
        @element.text(
          "No writes have been acknowledged in this session yet.",
          size_pt=theme.label_size_pt,
          color=theme.text_muted,
          wrap=true,
        ),
      )
    }
    for i, record in records {
      let key = match session.intents.get(record.intent_id) {
        Some(intent) =>
          match intent.replay_key() {
            Some(replay) => replay.as_str()
            None => "-"
          }
        None => "-"
      }
      // Read-only on purpose: a historical receipt describes what one write
      // returned when it landed, and feeding it back into `ResourceCache` would
      // overwrite the present with the past.
      let detail = match parse_task_item(record.decoded_output()) {
        Some(task) => "r\{task.revision} \"\{task.title}\""
        None => record.decoded_output().stringify()
      }
      rows.push(
        @element.div()
        .key(3100UL + i.to_uint64())
        .col()
        .w_pt(460.0)
        .padding(8.0)
        .gap(2.0)
        .radius(6.0)
        .bg(theme.bg_elevated)
        .border(1.0, theme.border)
        .child(
          @element.text(
            "#\{record.received_at_seq} · \{record.op_name} · intent \{record.intent_id}",
            size_pt=theme.label_size_pt,
            color=theme.text_primary,
            wrap=false,
          ),
        )
        .child(
          @element.text(
            "key \{key} · \{detail}",
            size_pt=theme.label_size_pt,
            color=theme.text_muted,
            wrap=true,
          ),
        ),
      )
    }
  }
  @element.div().col().gap(6.0).children(rows)
}

///|
/// How one field reads, for the conflict diff.
fn draft_text(value : @ob.FieldDraft?) -> String {
  match value {
    Some(RawText(text)) => text
    Some(Bool(flag)) => flag.to_string()
    Some(Absent) | None => "(unset)"
    Some(ExplicitNull) => "null"
    Some(Rows(_)) => "(rows)"
  }
}

///|
/// Which fields the remote write actually moved, as `pointer: local -> remote`.
/// A bare revision number does not tell the user what an agent changed.
fn conflict_diff(
  draft : @ob.DraftState,
  snapshot : @ob.ServerSnapshot,
) -> Array[String] {
  let lines : Array[String] = []
  for pointer in editable_pointers() {
    let remote = snapshot.field(pointer)
    guard remote is Some(_) else { continue }
    let mine = draft.field(pointer)
    if draft_text(mine) != draft_text(remote) {
      lines.push("\{pointer}: \{draft_text(mine)} -> \{draft_text(remote)}")
    }
  }
  lines
}

///|
fn conflict_banner(
  conflict : @ob.PendingConflict,
  draft : @ob.DraftState,
  updated_by : String,
  theme : @base.Theme,
) -> @element.Element[DeskMsg] {
  let snapshot = conflict.server_snapshot
  let revision = snapshot.revision.unwrap_or("?")
  let ready = snapshot.revision is Some(_) && snapshot.pointers().length() > 0
  let diff = conflict_diff(draft, snapshot)
  let summary = if !ready {
    "Reading the current task from the server..."
  } else if diff.is_empty() {
    "No field differs from your draft; only the revision moved."
  } else {
    diff.join(" · ")
  }
  @element.div()
  .col()
  .w_pt(480.0)
  .padding(12.0)
  .gap(8.0)
  .radius(8.0)
  .bg(theme.bg_elevated)
  .border(1.0, theme.border_error)
  .child(
    @element.text(
      "409 revision_conflict · \{updated_by} moved the task to r\{revision}",
      size_pt=theme.font_size_pt,
      color=theme.text_error,
      wrap=true,
    ),
  )
  .child(
    @element.text(
      summary,
      size_pt=theme.label_size_pt,
      color=theme.text_primary,
      wrap=true,
    ),
  )
  .child(
    // Until the snapshot lands both resolutions are disabled, so the pane needs
    // a way out that does not depend on the read succeeding: a failed
    // `tasks_get` used to leave all four buttons grey with the form still held
    // by `PendingConflictUnresolved`.
    if ready {
      @base.row(
        [
          @base.button("Reload from Server", ConflictReload, theme, 2010UL),
          @base.button(
            "Keep Local Draft",
            ConflictKeep,
            theme,
            2011UL,
            primary=true,
          ),
        ],
        gap=8.0,
      )
    } else {
      @base.row(
        [
          @base.button(
            "Retry Refresh",
            ConflictRetryRefresh,
            theme,
            2012UL,
            primary=true,
          ),
          @base.button("Cancel Conflict", ConflictCancel, theme, 2013UL),
        ],
        gap=8.0,
      )
    },
  )
}

///|
/// The recovery area for the one frozen write.
///
/// The buttons differ by reason, because the two reasons have different exits.
/// An unknown outcome is what replay exists for: the same key either hits the
/// stored receipt or lands for the first time, and either way the write happens
/// once. A key already bound to *other* arguments can never carry this payload,
/// so offering replay there is a loop -- the server refuses it for the same
/// reason every time -- and the way out is a read.
///
/// Both reasons gain `Mark Reconciled`, which is the only button that closes the
/// intent after the user has checked a read: `Reconcile (GET)` just fetches, and
/// without a way to then say "I have seen it" the recovery area never closed and
/// the form stayed locked.
fn frozen_banner(
  record : FrozenRecord,
  theme : @base.Theme,
) -> @element.Element[DeskMsg] {
  let (headline, detail) = match record.kind {
    OutcomeUnknown =>
      (
        "Outcome unknown for intent #\{record.intent_id} (\{record.op})",
        "The key \{record.key} stays frozen: the write may already have landed, so a new key could write it twice. Replay the same key, read the server and mark it reconciled, or abandon it.",
      )
    KeyCollision =>
      (
        "Key collision on intent #\{record.intent_id} (\{record.op})",
        "The server holds key \{record.key} against a different payload, so this one can never be sent under it -- replaying would be refused again. Read the server to see what landed, then mark it reconciled or abandon it.",
      )
  }
  let actions : Array[@element.Element[DeskMsg]] = []
  if record.kind is OutcomeUnknown {
    actions.push(
      @base.button("Replay Same Key", ReplayFrozen, theme, 2020UL, primary=true),
    )
  }
  actions.push(@base.button("Reconcile (GET)", ReconcileFrozen, theme, 2021UL))
  actions.push(
    @base.button(
      "Mark Reconciled",
      MarkReconciledFrozen,
      theme,
      2023UL,
      primary=record.kind is KeyCollision,
    ),
  )
  actions.push(@base.button("Abandon", AbandonFrozen, theme, 2022UL))
  @element.div()
  .col()
  .w_pt(480.0)
  .padding(12.0)
  .gap(8.0)
  .radius(8.0)
  .bg(theme.bg_elevated)
  .border(1.0, theme.border_error)
  .child(
    @element.text(
      headline,
      size_pt=theme.font_size_pt,
      color=theme.text_error,
      wrap=true,
    ),
  )
  .child(
    @element.text(
      detail,
      size_pt=theme.label_size_pt,
      color=theme.text_primary,
      wrap=true,
    ),
  )
  .child(@base.row(actions, gap=8.0))
}

///|
/// Shown when the open form edits a task the server no longer has.
fn orphan_banner(
  selected_id : String,
  theme : @base.Theme,
) -> @element.Element[DeskMsg] {
  @element.div()
  .col()
  .w_pt(480.0)
  .padding(12.0)
  .gap(6.0)
  .radius(8.0)
  .bg(theme.bg_elevated)
  .border(1.0, theme.border_error)
  .child(
    @element.text(
      "\{selected_id} was deleted remotely - copy your draft or switch task",
      size_pt=theme.font_size_pt,
      color=theme.text_error,
      wrap=true,
    ),
  )
  .child(
    @element.text(
      "Your unsaved edits are kept here on purpose; nothing has overwritten them. Saving would be refused, because the task is gone -- copy anything you need, then Discard Draft.",
      size_pt=theme.label_size_pt,
      color=theme.text_primary,
      wrap=true,
    ),
  )
  .child(
    @base.row(
      [@base.button("Discard Draft", DiscardDraft, theme, 2006UL)],
      gap=8.0,
    ),
  )
}

///|
fn desk_view(state : DeskState) -> @element.Element[DeskMsg] {
  let theme = if state.dark {
    @base.Theme::dark()
  } else {
    @base.Theme::light()
  }
  let overlays : Array[@element.OverlayEntry[DeskMsg]] = []
  let badge = state.sse.badge()
  let top_bar = @base.row(
    [
      @element.text(
        "TaskDesk · Human × Agent",
        size_pt=18.0,
        color=theme.text_primary,
        wrap=false,
      ),
      pill(badge, theme, accent=!(state.sse.phase is Live)),
      @base.spacer(),
      @base.button("Refresh", RefreshList, theme, 1001UL),
      @base.button("+ New Task", SwitchPane(CreateTask), theme, 1002UL),
      @base.button("Copy STDIO MCP Cmd", CopyMcpCommand, theme, 1003UL),
      @base.button(
        if state.dark {
          "Light"
        } else {
          "Dark"
        },
        ToggleTheme,
        theme,
        1004UL,
      ),
    ],
    gap=8.0,
  )

  // Left column: search, status filters, cards.
  let shown = filter_tasks(
    state.tasks,
    state.search.edit.committed_text(),
    state.status_filter,
  )
  // Two rows, because the five filters are 377pt of buttons and the sidebar's
  // content box is 264pt wide. NativeBit has no flex-wrap, so a single row did
  // not wrap: `Blocked` and `Done` were simply laid out past the sidebar's right
  // edge, unclickable and overlapping the detail pane.
  let filter_rows : Array[@element.Element[DeskMsg]] = []
  let row_a : Array[@element.Element[DeskMsg]] = []
  let row_b : Array[@element.Element[DeskMsg]] = []
  for i, entry in status_filters() {
    let (label, value) = entry
    let button = @base.button(
      label,
      SetStatusFilter(value),
      theme,
      1100UL + i.to_uint64(),
      primary=state.status_filter == value,
    )
    if i < FILTERS_PER_ROW {
      row_a.push(button)
    } else {
      row_b.push(button)
    }
  }
  filter_rows.push(@base.row(row_a, gap=4.0))
  if !row_b.is_empty() {
    filter_rows.push(@base.row(row_b, gap=4.0))
  }
  let cards : Array[@element.Element[DeskMsg]] = []
  for i, task in shown {
    cards.push(
      task_card(
        task,
        state.pane is EditTask && task.id == state.selected_id,
        theme,
        i,
      ),
    )
  }
  // The cards scroll; the search box and the filters stay put.
  //
  // A node is a scroll container when it clips *and* its content is taller than
  // its box (`nativebit/engine/runtime.mbt`), which is why the cards carry
  // `flex_shrink(0)`: a column shrinks its children to fit by default, so
  // without it twelve cards would compress to fill the box, nothing would
  // overflow, and the pane would silently refuse to scroll.
  let card_list = @element.div()
    .key(SIDEBAR_LIST_KEY)
    .col()
    .w(Pct(100.0))
    .flex_grow(1.0)
    .flex_shrink(1.0)
    .gap(8.0)
    .overflow(Clip)
    .children(cards)
  let body_h = body_height_pt(state)
  let sidebar = @element.div()
    .col()
    .w_pt(284.0)
    .flex_shrink(0.0)
    .h_pt(body_h)
    .overflow(Clip)
    .padding(10.0)
    .gap(8.0)
    .radius(10.0)
    .bg(theme.bg_input)
    .border(1.0, theme.border)
    .child(
      @base.text_input_view(
        state.search,
        ev => Search(ev),
        theme,
        1010UL,
        label="Search title or id",
        show_clear=true,
        width_pt=244.0,
      ).flex_shrink(0.0),
    )
    .child(
      @element.div()
      .col()
      .w(Pct(100.0))
      .gap(4.0)
      .flex_shrink(0.0)
      .children(filter_rows),
    )
    .child(
      @element.text(
        "\{shown.length()} of \{state.tasks.length()} tasks",
        size_pt=theme.label_size_pt,
        color=theme.text_muted,
        wrap=false,
      ).flex_shrink(0.0),
    )
    .child(card_list)

  // Right column: the full-widget form plus every recovery affordance.
  let detail : Array[@element.Element[DeskMsg]] = []
  let session = state.driver.session()
  let receipts = session.receipts.records_for(session.identity).length()
  let in_flight = state.driver.in_flight().length()
  match state.pane {
    EditTask =>
      if state.driver.draft(state.edit_form_id) is Some(draft) {
        let updated_by = match find_task(state.tasks, state.selected_id) {
          Some(task) => task.updated_by
          None => "?"
        }
        detail.push(
          @base.row(
            [
              @element.text(
                "Edit \{state.selected_id}",
                size_pt=16.0,
                color=theme.text_primary,
                wrap=false,
              ),
              pill("rev: \{draft.base_revision.unwrap_or("?")}", theme),
              pill("gen: \{draft.edit_gen}", theme),
              pill("dirty: \{draft.dirty}", theme, accent=draft.dirty),
              pill(
                "composing: \{draft.is_composing()}",
                theme,
                accent=draft.is_composing(),
              ),
              pill("receipts: \{receipts}", theme),
              pill("in_flight: \{in_flight}", theme, accent=in_flight > 0),
              pill("by \{updated_by}", theme),
            ],
            gap=6.0,
          ),
        )
        let rendered = @ob.render_form(
          state=state.edit_view,
          draft~,
          config=state.edit_config,
          plans=state.edit_plans,
          errors=state.edit_errors,
          theme~,
          lift=ev => EditField(ev),
          width_pt=460.0,
        )
        for overlay in rendered.overlays {
          overlays.push(overlay)
        }
        detail.push(rendered.root)
        let blocked = state.frozen is Some(_) ||
          draft.pending_conflict() is Some(_) ||
          state.selected_orphaned
        let actions : Array[@element.Element[DeskMsg]] = [
          @base.button(
            "Save Task (PATCH)",
            SubmitEdit,
            theme,
            2001UL,
            primary=true,
            disabled=blocked,
          ),
        ]
        if state.confirm_delete {
          actions.push(
            @base.button(
              "Confirm Delete",
              ConfirmDelete,
              theme,
              2002UL,
              disabled=state.frozen is Some(_) || state.selected_orphaned,
            ),
          )
          actions.push(@base.button("Cancel", CancelDelete, theme, 2003UL))
        } else {
          actions.push(
            @base.button(
              "Delete Task",
              AskDelete,
              theme,
              2004UL,
              disabled=blocked,
            ),
          )
        }
        // The way out of a draft that cannot be saved. Offered whenever there
        // is something to discard, because being dirty is exactly what stops
        // the user switching task.
        if draft.is_locked() || state.selected_orphaned {
          actions.push(
            @base.button(
              "Discard Draft",
              DiscardDraft,
              theme,
              2005UL,
              disabled=state.edit_is_frozen(),
            ),
          )
        }
        detail.push(@base.row(actions, gap=8.0))
        if state.selected_orphaned {
          detail.push(orphan_banner(state.selected_id, theme))
        }
        if draft.pending_conflict() is Some(conflict) {
          detail.push(conflict_banner(conflict, draft, updated_by, theme))
        }
      } else {
        detail.push(
          @element.text(
            "Loading tasks from \{state.base_url}...",
            size_pt=theme.font_size_pt,
            color=theme.text_muted,
            wrap=true,
          ),
        )
      }
    CreateTask =>
      if state.driver.draft(state.create_form_id) is Some(draft) {
        detail.push(
          @base.row(
            [
              @element.text(
                "New Task (POST /tasks)",
                size_pt=16.0,
                color=theme.text_primary,
                wrap=false,
              ),
              pill("dirty: \{draft.dirty}", theme, accent=draft.dirty),
              pill(
                "composing: \{draft.is_composing()}",
                theme,
                accent=draft.is_composing(),
              ),
              pill("in_flight: \{in_flight}", theme, accent=in_flight > 0),
              @base.spacer(),
              @base.button("Back to Edit", SwitchPane(EditTask), theme, 2030UL),
            ],
            gap=6.0,
          ),
        )
        let rendered = @ob.render_form(
          state=state.create_view,
          draft~,
          config=state.create_config,
          plans=state.create_plans,
          errors=state.create_errors,
          theme~,
          lift=ev => CreateField(ev),
          width_pt=460.0,
        )
        for overlay in rendered.overlays {
          overlays.push(overlay)
        }
        detail.push(rendered.root)
        detail.push(
          @base.row(
            [
              @base.button(
                "Create Task (POST)",
                SubmitCreate,
                theme,
                2031UL,
                primary=true,
                disabled=state.frozen is Some(_),
              ),
            ],
            gap=8.0,
          ),
        )
      }
  }
  if state.frozen is Some(record) {
    detail.push(frozen_banner(record, theme))
  }
  detail.push(receipts_drawer(state, theme))
  // Same deal on the right: the form, its recovery banners and an expanded
  // receipts drawer are together far taller than 720pt, so the detail column
  // clips and scrolls rather than pushing its own bottom off the window.
  let detail_rows : Array[@element.Element[DeskMsg]] = detail.map(row => {
    row.flex_shrink(0.0)
  })
  let right = @element.div()
    .col()
    .flex_grow(1.0)
    .h_pt(body_h)
    .overflow(Clip)
    .padding(16.0)
    .radius(10.0)
    .bg(theme.bg_input)
    .border(1.0, theme.border)
    .child(
      @element.div()
      .key(DETAIL_SCROLL_KEY)
      .col()
      .w(Pct(100.0))
      .flex_grow(1.0)
      .flex_shrink(1.0)
      .gap(12.0)
      .overflow(Clip)
      .children(detail_rows),
    )
  let body = @element.div()
    .row()
    .w(Pct(100.0))
    .h_pt(body_h)
    .flex_grow(1.0)
    .flex_shrink(0.0)
    .gap(14.0)
    .child(sidebar)
    .child(right)
  let root = @element.div()
    .col()
    .w(Pct(100.0))
    .h(Pct(100.0))
    .padding(16.0)
    .gap(12.0)
    .bg(theme.bg_surface)
    .child(top_bar)
    .child(@base.divider(theme))
    .child(body)
    .child(
      @element.text(
        state.status_line,
        size_pt=theme.label_size_pt,
        color=theme.text_muted,
        wrap=true,
      ),
    )
  @element.layer_stack(root, overlays)
}
