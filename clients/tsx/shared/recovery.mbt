///|
priv struct RecoveryPanel {
  controls : Array[Int32]
  mut receipts : Array[(UInt64, @runtime_bridge.BridgeReceipt)]
  mut receipt_at : Int32
}

///|
fn RecoveryPanel::new() -> RecoveryPanel {
  { controls: [], receipts: [], receipt_at: 0, }
}

///|
fn SliceController::mount_recovery(self : SliceController) -> Unit {
  for style in [52, 53, 54, 55, 56, 57, 61, 62, 63, 65] {
    self.shell.recovery.controls.push(
      self.host.text_handle_by_style(style).unwrap_or(0),
    )
  }
  for style in [64, 66] {
    self.shell.recovery.controls.push(
      self.host.box_handle_by_style(style).unwrap_or(0),
    )
  }
  self.sync_recovery() |> ignore
}

///|
fn SliceController::sync_orphan(self : SliceController) -> Unit {
  let form = self.edit_form()
  guard self.forms.slots.get(form) is Some(slot) else { return }
  let st = @runtime_abi.FormPort::status(self.forms, form)
  slot.orphaned = slot.task_id != "" &&
    self.feed.loads() > 0 &&
    self.feed.find(slot.task_id) is None &&
    (
      st.dirty ||
      st.secret_has_value ||
      st.has_conflict ||
      self.host.composing_form() == Some(form)
    )
}

///|
fn SliceController::discard_draft(self : SliceController) -> Unit {
  let form = self.edit_form()
  guard !self.forms.pinned(form) else { return }
  let row = match self.feed.find(self.forms.task_of(form)) {
    Some(row) => Some(row)
    None => self.feed.rows().get(0)
  }
  match row {
    Some(row) if self.forms.retarget(form, row) => self.select_key(row.id)
    None if self.forms.clear(form, keep_draft=false) => self.select_key("")
    _ => return
  }
  self.shell.confirming = None
  self.sync_panes()
  self.shell.record_interaction_notice("Discarded the draft")
}

///|
fn SliceController::draft_metadata(
  self : SliceController,
  form : Int32,
) -> @runtime_bridge.BridgeDraftMetadata? {
  self.forms.bridge.draft_metadata(self.forms.bridge_h(form))
}

///|
fn SliceController::frozen_write(
  self : SliceController,
) -> (Int32, @runtime_bridge.BridgeFrozenKind)? {
  for form in self.write_forms() {
    if self.draft_metadata(form) is Some({ frozen_kind: Some(kind), .. }) {
      return Some((form, kind))
    }
  }
  None
}

///|
fn SliceController::sync_recovery(self : SliceController) -> Bool {
  let panel = self.shell.recovery
  guard panel.controls.get(0) is Some(metadata_h) && metadata_h > 0 else {
    return false
  }
  let form = self.edit_form()
  let task = self.forms.task_of(form)
  let st = @runtime_abi.FormPort::status(self.forms, form)
  let meta = self.draft_metadata(form)
  let orphaned = self.forms.slots.get(form) is Some({ orphaned: true, .. })
  let composing = self.host.composing_form() == Some(form)
  let can_discard = st.dirty ||
    st.secret_has_value ||
    st.has_conflict ||
    orphaned ||
    composing
  let frozen = self.frozen_write()
  let failed = meta is Some({ conflict_read_failed: true, .. })
  let ready = meta is Some({ conflict_ready: true, .. })
  let choices = [
    task != "",
    orphaned,
    can_discard && !self.forms.pinned(form),
    st.has_conflict,
    st.has_conflict && failed && !st.in_flight,
    st.has_conflict && (failed || st.in_flight),
    frozen is Some((_, OutcomeUnknown)),
    st.has_conflict && !st.in_flight && (ready || !failed),
    st.has_conflict && !st.in_flight && (ready || !failed),
    frozen is Some(_),
    frozen is Some(_),
    st.has_conflict,
  ]
  for index, show in choices {
    let h = panel.controls[index]
    if h > 0 {
      self.host.nb_rt_set_visible(h, show.to_int()) |> ignore
    }
  }
  if task != "" && meta is Some(meta) {
    let rev = meta.base_revision.unwrap_or("?")
    let gen = meta.edit_gen
    let by = match self.feed.find(task) {
      Some(row) => row.updated_by
      None => "?"
    }
    let counts = panel.receipts.length()
    let text = "rev: " +
      rev +
      " · gen: " +
      gen.to_string() +
      " · dirty: " +
      st.dirty.to_string() +
      " · composing: " +
      composing.to_string() +
      "\nreceipts: " +
      counts.to_string() +
      " · in_flight: " +
      st.in_flight.to_string() +
      " · by " +
      by
    self.host.nb_rt_set_text(metadata_h, text) |> ignore
  }
  if panel.controls[3] > 0 {
    self.host.nb_rt_set_text(
      panel.controls[3],
      if failed {
        "Read failed"
      } else {
        "The server task changed."
      },
    )
    |> ignore
  }
  if panel.controls[9] > 0 {
    self.host.nb_rt_set_text(
      panel.controls[9],
      if frozen is Some((_, KeyCollision)) {
        "Key collision."
      } else {
        "Write outcome unknown."
      },
    )
    |> ignore
  }
  let receipt = self.host.text_handle_by_style(58).unwrap_or(0)
  if receipt > 0 {
    let index = panel.receipts.length() - 1 - panel.receipt_at
    let text = match panel.receipts.get(index) {
      Some((intent, receipt)) => {
        let detail = match parse_task_item(receipt.output) {
          Some(row) => "r" + row.revision.to_string() + " " + row.title
          None => "Acknowledged"
        }
        "#" +
        receipt.received_at_seq.to_string() +
        " · " +
        receipt.op_name +
        " · intent " +
        intent.to_string() +
        "\n" +
        detail
      }
      None => "No receipts yet"
    }
    self.host.nb_rt_set_text(receipt, text) |> ignore
  }
  self.host.needs_frame()
}

///|
fn SliceController::update_receipts(self : SliceController) -> Unit {
  let panel = self.shell.recovery
  panel.receipts = self.forms.bridge.recent_receipts()
  panel.receipt_at = 0
}

///|
fn SliceController::move_receipt(self : SliceController, step : Int32) -> Unit {
  let panel = self.shell.recovery
  panel.receipt_at = (panel.receipt_at + step)
    .max(0)
    .min((panel.receipts.length() - 1).max(0))
}
