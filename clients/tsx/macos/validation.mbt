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
/// from the response used by the packaged smoke.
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
  if self.observe_smoke && completion is Some((ticket, result)) {
    for (id, request) in jobs {
      guard id == ticket && request.verb is (Post | Patch | Delete) else {
        continue
      }
      self.review_messages.remove(request.verb)
      if result is Ok(reply) && review_message(reply) is Some(message) {
        self.review_messages[request.verb] = message
      }
      self.write_key = request.header("Idempotency-Key").unwrap_or("")
      if request.verb is Post &&
        request.body is Some(Object(fields)) &&
        fields.get("audit_note") == Some(Json::string(smoke_audit_marker)) {
        self.audit_staged = true
      }
    }
  }
  completion
}

///|
/// The packaged smoke checks that the recognized server message reaches NBAX.
fn App::publish_smoke_review_message(self : App) -> Unit {
  guard self.bridge_wire.observe_smoke &&
    self.ctl.visible_form() != self.ctl.edit_form() &&
    self.bridge_wire.review_messages.get(Post) is Some(message) &&
    self.host.text_handle_by_style(78) is Some(node) else {
    return
  }
  self.host.nb_rt_set_text(node, message) |> ignore
}
