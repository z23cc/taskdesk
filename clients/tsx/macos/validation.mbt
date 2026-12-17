///|
struct MacBridgeTransport {
  pool : @ob_macos.ClientPool
  observe_smoke : Bool
  review_messages : Map[@spec.HttpMethod, String]
  mut audit_staged : Bool
  mut write_key : String
}

///|
/// Only the published cross-field rule and a generated task ID are accepted
/// from the response. Other validation errors use their public field code.
fn review_message(reply : @transport.HttpReply) -> String? {
  guard reply.status == 422 &&
    @transport.parse_body(reply.body) is Parsed(Object(problem)) &&
    problem.get("code") == Some(Json::string("task.validation")) &&
    problem.get("field_errors") is Some(Array(errors)) else {
    return None
  }
  let prefix = "Task 'tsk_"
  let suffix = "' still needs review and cannot be marked done."
  for error in errors {
    guard error is Object(fields) &&
      fields.get("pointer") == Some(Json::string("/needs_review")) &&
      fields.get("message") is Some(String(message)) &&
      message.length() == prefix.length() + 12 + suffix.length() &&
      message.has_prefix(prefix) &&
      message.has_suffix(suffix) else {
      continue
    }
    let id = message.exact_view(start=prefix.length(), end=prefix.length() + 12)
    guard id.iter().all(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) else {
      continue
    }
    return Some(message)
  }
  None
}

///|
impl @transport.HttpTransport for MacBridgeTransport with fn poll(self, jobs) {
  let completion = @transport.HttpTransport::poll(self.pool, jobs)
  if completion is Some((ticket, result)) {
    for (id, request) in jobs {
      guard id == ticket && request.verb is (Post | Patch | Delete) else {
        continue
      }
      self.review_messages.remove(request.verb)
      if result is Ok(reply) && review_message(reply) is Some(message) {
        self.review_messages[request.verb] = message
      }
      if self.observe_smoke {
        self.write_key = request.header("Idempotency-Key").unwrap_or("")
        if request.verb is Post &&
          request.body is Some(Object(fields)) &&
          fields.get("audit_note") == Some(Json::string(smoke_audit_marker)) {
          self.audit_staged = true
        }
      }
    }
  }
  completion
}

///|
struct ValidationMessages {
  form : Int32
  errors : Array[(String, String)]
  scope : Int32
}

///|
fn App::sync_validation_messages(self : App) -> Bool {
  let form = self.ctl.visible_form()
  let errors = @runtime_abi.FormPort::status(self.ctl.forms(), form).field_errors
  if self.validation is Some(current) {
    if current.form == form && current.errors == errors {
      return false
    }
    self.host.nb_rt_scope_dispose(current.scope) |> ignore
    self.validation = None
  } else if errors.is_empty() {
    return false
  }
  if !errors.is_empty() {
    let scope = self.host.nb_rt_scope_child(self.host.root_scope())
    let verb : @spec.HttpMethod = if form == self.ctl.edit_form() {
      Patch
    } else {
      Post
    }
    for i, (pointer, code) in errors {
      let fallback = pointer + ": " + code
      let text = if pointer == "/needs_review" {
        self.bridge_wire.review_messages.get(verb).unwrap_or(fallback)
      } else {
        fallback
      }
      let node = self.host.nb_rt_create_text(
        scope,
        self.host.root_node(),
        0x4400 + i,
        0x525245,
        text,
        26,
      )
      self.host.bind_field_error_message(node, Some(form), pointer) |> ignore
    }
    self.validation = Some({ form, errors, scope, })
  }
  true
}
