///|
let validation_pointers : FixedArray[String] = [
  "/title", "/status", "/priority", "/needs_review", "/audit_note",
]

///|
/// TSX mounts the error rows hidden. The host owns their visibility once the form settles.
fn SliceController::sync_validation(self : SliceController) -> Unit {
  let shell = self.shell
  let errors = @runtime_abi.FormPort::status(self.forms, self.visible_form()).field_errors
  let offset = if shell.creating { 5 } else { 0 }
  for i, pointer in validation_pointers {
    let show = errors.iter().any(error => error.0 == pointer)
    self.host.nb_rt_set_visible(shell.validation[offset + i], show.to_int())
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
