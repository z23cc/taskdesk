///|
let validation_pointers : FixedArray[String] = [
  "/title", "/status", "/priority", "/needs_review", "/audit_note",
]

///|
let local_validation_messages : FixedArray[String] = [
  "Use 3 to 120 characters.", "Choose a valid status.", "Choose a priority from 1 to 5.",
  "Clear Needs review before marking this task Done.", "Use 1 to 500 characters for the audit note.",
]

///|
/// TSX mounts the error rows hidden. The host owns their visibility once the form settles.
fn SliceController::sync_validation(self : SliceController) -> Unit {
  let shell = self.shell
  let form = self.visible_form()
  let errors = @runtime_abi.FormPort::status(self.forms, form).field_errors
  let offset = if shell.creating { 5 } else { 0 }
  for i, pointer in validation_pointers {
    let index = offset + i
    let show = errors.iter().any(error => error.0 == pointer)
    if show {
      self.host.nb_rt_set_text(
        shell.validation_text[index],
        local_validation_messages[i],
      )
      |> ignore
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
