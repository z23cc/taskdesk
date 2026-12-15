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
pub fn stdio_identity(subject~ : String = STDIO_SUBJECT) -> @wb.Identity {
  @wb.Identity::new(subject~, tenant=TENANT, scopes=[
    "tasks:read", "tasks:write",
  ])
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
pub impl @wb.Authenticator for BearerAuth with fn authenticate(self, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    ["Bearer human-alice"] => Authenticated(self.human, via=Bearer)
    ["Bearer agent-bot"] => Authenticated(self.agent, via=Bearer)
    ["Bearer reader"] => Authenticated(self.reader, via=Bearer)
    _ => Invalid(@wb.PolicyError::Unauthenticated("invalid bearer token"))
  }
}
