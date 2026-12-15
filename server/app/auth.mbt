///|
/// Every HTTP identity shares one tenant; subjects stay strictly separated so a
/// receipt written by `human-alice` is never replayable by `agent-bot`.
pub const TENANT : String = "local"

///|
/// Default subject of a `--stdio` MCP launch (an external agent process).
pub const STDIO_SUBJECT : String = "agent-stdio"

///|
pub fn human_identity() -> @wb.Identity {
  @wb.Identity::new(subject="human-alice", tenant=TENANT, scopes=[
    "tasks:read", "tasks:write",
  ])
}

///|
pub fn agent_identity() -> @wb.Identity {
  @wb.Identity::new(subject="agent-bot", tenant=TENANT, scopes=[
    "tasks:read", "tasks:write",
  ])
}

///|
pub fn reader_identity() -> @wb.Identity {
  @wb.Identity::new(subject="reader", tenant=TENANT, scopes=["tasks:read"])
}

///|
/// Longest subject the contract can represent. `TaskItem::updated_by` and the
/// `change_log.actor` column both stop here, so a longer subject would write a
/// row that its own output schema rejects.
pub const MAX_SUBJECT_LEN : Int32 = 64

///|
/// Trim a subject and confirm the contract can carry it. Returns `None` for a
/// blank or over-long subject so the caller can refuse before it opens a store.
///
/// Counted in characters, not UTF-16 units: that is what the schema's `max_len`
/// and SQLite's `length()` both count, so all three agree on the same subject.
pub fn normalize_subject(raw : String) -> String? {
  let subject = raw.trim().to_owned()
  if subject.is_empty() || subject.char_length() > MAX_SUBJECT_LEN {
    None
  } else {
    Some(subject)
  }
}

///|
/// `None` rather than a silently truncated subject: an unrepresentable subject
/// has to stop the launch, not reach a write. An invalid `--subject` is a
/// configuration mistake, not a contract fault, so it is deliberately not
/// modelled as a `TaskError` the wire could ever carry.
pub fn stdio_identity(subject~ : String = STDIO_SUBJECT) -> @wb.Identity? {
  match normalize_subject(subject) {
    Some(valid) =>
      Some(
        @wb.Identity::new(subject=valid, tenant=TENANT, scopes=[
          "tasks:read", "tasks:write",
        ]),
      )
    None => None
  }
}

///|
/// Fixed loopback bearer tokens shared by HTTP, Streamable HTTP MCP and SSE.
/// The token string is the subject name, so a desktop or agent operator only has
/// to remember who they are.
pub struct BearerAuth {
  priv human : @wb.Identity
  priv agent : @wb.Identity
  priv reader : @wb.Identity
}

///|
pub fn BearerAuth::new() -> BearerAuth {
  {
    human: human_identity(),
    agent: agent_identity(),
    reader: reader_identity(),
  }
}

///|
/// RFC 9110 §11.1: the auth scheme is case-insensitive, so `bearer` and `BEARER`
/// name the same scheme as `Bearer`. The token itself stays case-sensitive.
fn bearer_token(header : String) -> String? {
  let trimmed = header.trim().to_owned()
  guard trimmed.length() > 7 else { return None }
  guard trimmed[0:6].to_owned().to_lower() == "bearer" else { return None }
  guard trimmed[6] == ' ' else { return None }
  let token = trimmed[7:].trim().to_owned()
  if token.is_empty() {
    None
  } else {
    Some(token)
  }
}

///|
pub impl @wb.Authenticator for BearerAuth with fn authenticate(self, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    [single] =>
      match bearer_token(single) {
        Some("human-alice") => Authenticated(self.human, via=Bearer)
        Some("agent-bot") => Authenticated(self.agent, via=Bearer)
        Some("reader") => Authenticated(self.reader, via=Bearer)
        _ => Invalid(@wb.PolicyError::Unauthenticated("invalid bearer token"))
      }
    // Several Authorization headers are always ambiguous; never guess which wins.
    _ => Invalid(@wb.PolicyError::Unauthenticated("invalid bearer token"))
  }
}
