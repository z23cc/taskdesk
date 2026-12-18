///|
let validation_pointers : FixedArray[String] = [
  "/title", "/status", "/priority", "/needs_review", "/audit_note",
]

///|
let local_validation_messages : FixedArray[String] = [
  "Use 3 to 120 characters.", "Choose a valid status.", "Choose a priority from 1 to 5.",
  "Choose whether this task needs review.", "Use 1 to 500 characters for the audit note.",
]

///|
priv struct ValidationTransport {
  forms : TaskForms
  transport : &@transport.HttpTransport
}

///|
impl @transport.HttpTransport for ValidationTransport with fn poll(self, jobs) {
  let completion = self.transport.poll(jobs)
  if completion is Some((ticket, Ok(reply))) && reply.status == 422 {
    for (id, request) in jobs {
      if id == ticket {
        match request.verb {
          Post => self.forms.capture_validation(CREATE_OP, reply.body)
          Patch => self.forms.capture_validation(EDIT_OP, reply.body)
          _ => ()
        }
        break
      }
    }
  }
  completion
}

///|
/// The write gate permits one live write. A readback may also be in flight,
/// so only the matching create or edit response can supply field messages.
fn TaskForms::capture_validation(
  self : TaskForms,
  op : String,
  body : String,
) -> Unit {
  for _, slot in self.slots {
    guard slot.op_name == op &&
      self.bridge.form_status(slot.bridge_h) is Some({ in_flight: true, .. }) else {
      continue
    }
    slot.server_validation = true
    guard @transport.parse_body(body) is Parsed(Object(problem)) &&
      problem.get("field_errors") is Some(Array(errors)) else {
      return
    }
    for error in errors {
      guard error is Object(fields) &&
        fields.get("pointer") is Some(String(pointer)) &&
        pointer is ("/title" | "/status" | "/priority" | "/needs_review") &&
        fields.get("message") is Some(String(message)) &&
        !message.is_empty() else {
        continue
      }
      slot.validation_messages[pointer] = message
    }
    break
  }
}

///|
/// TSX mounts the error rows hidden. The host owns their visibility once the form settles.
fn SliceController::sync_validation(self : SliceController) -> Unit {
  let shell = self.shell
  let form = self.visible_form()
  let errors = @runtime_abi.FormPort::status(self.forms, form).field_errors
  let slot = self.forms.slots.get(form)
  let offset = if shell.creating { 5 } else { 0 }
  for i, pointer in validation_pointers {
    let index = offset + i
    let mut show = false
    if errors.iter().any(error => error.0 == pointer) {
      let message = match slot {
        Some(slot) if slot.server_validation =>
          slot.validation_messages.get(pointer)
        _ => Some(local_validation_messages[i])
      }
      if message is Some(text) {
        self.host.nb_rt_set_text(shell.validation_text[index], text) |> ignore
        show = true
      }
    }
    self.host.nb_rt_set_visible(shell.validation[index], show.to_int())
    |> ignore
  }
}

///|
/// The edit and create widgets keep their runtime form handles when drafts retarget.
pub fn SliceController::bind_validation_messages(
  self : SliceController,
) -> Unit {
  for pane, form in [self.edit_form(), self.operation_form(CREATE_OP)] {
    for field, pointer in validation_pointers {
      if self.host.text_handle_by_style(70 + pane * 5 + field) is Some(node) {
        self.host.bind_field_error_message(node, Some(form), pointer) |> ignore
      }
    }
  }
}
