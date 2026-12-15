///|
pub const SERVICE_NAME : String = "taskdesk"

///|
pub const SERVICE_VERSION : String = "0.1.0"

///|
fn scoped_cap(
  scopes : Array[String],
) -> @wb.Policy[@db.TaskSqliteStore, (@db.TaskSqliteStore, @wb.Principal)] {
  @wb.Policy::authenticated(scopes~, grant=(store, principal) => {
    (store, principal)
  })
}

///|
/// The five TaskDesk operations, shared verbatim by REST, Streamable HTTP MCP
/// and STDIO MCP.
pub fn taskdesk_app() -> @wb.App[@db.TaskSqliteStore] {
  let app : @wb.App[@db.TaskSqliteStore] = @wb.App::new()
  app.add(
    @wb.bind(@api.tasks_list_spec(), scoped_cap(["tasks:read"]), (cap, input) => {
      let (store, _) = cap
      store.list_tasks(input)
    }),
  )
  app.add(
    @wb.bind(@api.tasks_get_spec(), scoped_cap(["tasks:read"]), (cap, input) => {
      let (store, _) = cap
      store.get_task(input.id)
    }),
  )
  app.add(
    @wb.bind(@api.tasks_create_spec(), scoped_cap(["tasks:write"]), (cap, input) => {
      let (store, principal) = cap
      store.create_task(principal, input)
    }),
  )
  app.add(
    @wb.bind(@api.tasks_update_spec(), scoped_cap(["tasks:write"]), (cap, input) => {
      let (store, principal) = cap
      store.update_task(principal, input)
    }),
  )
  app.add(
    @wb.bind(@api.tasks_delete_spec(), scoped_cap(["tasks:write"]), (cap, input) => {
      let (store, principal) = cap
      store.delete_task(principal, input)
    }),
  )
  app
}

///|
pub fn discovery_config() -> @wb.DiscoveryConfig {
  @wb.DiscoveryConfig::new(
    title="TaskDesk",
    version=SERVICE_VERSION,
    description="Persistent SQLite task desk for humans and agents: REST, Streamable HTTP MCP, STDIO MCP and a cross-process SSE change stream.",
  )
}

///|
pub fn server_info() -> @wb.ServerInfo {
  @wb.ServerInfo::new(name=SERVICE_NAME, version=SERVICE_VERSION)
}

///|
pub fn build_mcp(
  app : @wb.App[@db.TaskSqliteStore],
  deps~ : @wb.RuntimeDeps,
) -> @wb.McpServer[@db.TaskSqliteStore] {
  @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(server_info=server_info(), deps~),
  )
}

///|
/// Health probe outside the contract surface: no identity, no replay store, so
/// a supervisor can poll it before any token is provisioned.
fn register_ping_route(router : @wb.Router[@db.TaskSqliteStore]) -> Unit {
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/ping",
      reason="Unauthenticated liveness probe for supervisors and launch scripts",
      access=Public,
      handler=(_store, _principal, _req, _params) => {
        @wb.HttpResponse::json(200, {
          "status": "ok",
          "service": SERVICE_NAME,
          "version": SERVICE_VERSION,
        })
      },
    ),
  )
}

///|
/// Full HTTP surface: the five contract ops, `/mcp`, `/events`, `/ping` and the
/// `/openapi.json` + `/llms.txt` discovery routes.
pub fn build_router(
  app : @wb.App[@db.TaskSqliteStore],
  deps~ : @wb.RuntimeDeps,
  mcp_mount~ : @wb.McpMount[@db.TaskSqliteStore],
) -> @wb.Router[@db.TaskSqliteStore] {
  let router = @wb.Router::new(
    app,
    authenticator=BearerAuth::new() as &@wb.Authenticator,
    config=@wb.RouterConfig::new(
      discovery=discovery_config(),
      deps~,
      mcp_mount~,
    ),
  )
  register_ping_route(router)
  register_events_route(router)
  router
}
