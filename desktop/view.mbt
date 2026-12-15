// The window. Every control is keyed, so NBAX v5 publishes a stable tree and
// the accessibility bits (`ax_invalid`, `ErrorMessage`) stay attached to the
// field they belong to.

///|
/// White on `theme.bg_selected`, the one pairing that stays readable in both
/// the light and the dark theme.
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
fn audit_slot(
  ctx : @ob.NativeFieldCtx[DeskMsg],
  model : @base.TextInputModel,
  lift : (@base.TextInputEvent) -> DeskMsg,
) -> @element.Element[DeskMsg] {
  let chars = match ctx.value {
    RawText(text) => text.length()
    _ => 0
  }
  @element.div()
  .col()
  .gap(4.0)
  .child(
    @base.text_input_view(
      model,
      lift,
      ctx.theme,
      ctx.input_key,
      label="\{ctx.label} [\{chars} chars, never stored]",
      error=ctx.error,
      width_pt=460.0,
    ),
  )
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
  .w_pt(262.0)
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
    @base.row(
      [
        @base.button(
          "Reload from Server",
          ConflictReload,
          theme,
          2010UL,
          disabled=!ready,
        ),
        @base.button(
          "Keep Local Draft",
          ConflictKeep,
          theme,
          2011UL,
          primary=true,
          disabled=!ready,
        ),
      ],
      gap=8.0,
    ),
  )
}

///|
fn frozen_banner(
  state : DeskState,
  intent_id : UInt64,
  theme : @base.Theme,
) -> @element.Element[DeskMsg] {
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
      "Outcome unknown for intent #\{intent_id}",
      size_pt=theme.font_size_pt,
      color=theme.text_error,
      wrap=true,
    ),
  )
  .child(
    @element.text(
      "The key \{state.last_key} stays frozen: the write may already have landed, so a new key could write it twice. Replay the same key, reconcile with a read, or abandon it.",
      size_pt=theme.label_size_pt,
      color=theme.text_primary,
      wrap=true,
    ),
  )
  .child(
    @base.row(
      [
        @base.button(
          "Replay Same Key",
          ReplayFrozen,
          theme,
          2020UL,
          primary=true,
        ),
        @base.button("Reconcile (GET)", ReconcileFrozen, theme, 2021UL),
        @base.button("Abandon", AbandonFrozen, theme, 2022UL),
      ],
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
  let filters : Array[@element.Element[DeskMsg]] = []
  for i, entry in status_filters() {
    let (label, value) = entry
    filters.push(
      @base.button(
        label,
        SetStatusFilter(value),
        theme,
        1100UL + i.to_uint64(),
        primary=state.status_filter == value,
      ),
    )
  }
  let left : Array[@element.Element[DeskMsg]] = [
    @base.text_input_view(
      state.search,
      ev => Search(ev),
      theme,
      1010UL,
      label="Search title or id",
      show_clear=true,
      width_pt=244.0,
    ),
    @base.row(filters, gap=4.0),
    @element.text(
      "\{shown.length()} of \{state.tasks.length()} tasks",
      size_pt=theme.label_size_pt,
      color=theme.text_muted,
      wrap=false,
    ),
  ]
  for i, task in shown {
    left.push(
      task_card(
        task,
        state.pane is EditTask && task.id == state.selected_id,
        theme,
        i,
      ),
    )
  }
  let sidebar = @element.div()
    .col()
    .w_pt(284.0)
    .h(Pct(100.0))
    .padding(10.0)
    .gap(8.0)
    .radius(10.0)
    .bg(theme.bg_input)
    .border(1.0, theme.border)
    .children(left)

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
        let blocked = state.frozen_intent is Some(_) ||
          draft.pending_conflict() is Some(_)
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
              disabled=state.frozen_intent is Some(_),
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
        detail.push(@base.row(actions, gap=8.0))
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
                disabled=state.frozen_intent is Some(_),
              ),
            ],
            gap=8.0,
          ),
        )
      }
  }
  if state.frozen_intent is Some(intent_id) {
    detail.push(frozen_banner(state, intent_id, theme))
  }
  detail.push(receipts_drawer(state, theme))
  let right = @element.div()
    .col()
    .flex_grow(1.0)
    .h(Pct(100.0))
    .padding(16.0)
    .gap(12.0)
    .radius(10.0)
    .bg(theme.bg_input)
    .border(1.0, theme.border)
    .children(detail)
  let body = @element.div()
    .row()
    .w(Pct(100.0))
    .flex_grow(1.0)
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
