///|
/// Lifecycle state of a task. Shared verbatim by the server, the macOS desktop
/// client and every external MCP agent.
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum TaskStatus {
  Open
  InProgress
  Blocked
  Done
}

///|
pub fn task_status_schema() -> @wb.Schema[TaskStatus] {
  @wb.enum_str(
    [
      ("open", Open),
      ("in_progress", InProgress),
      ("blocked", Blocked),
      ("done", Done),
    ],
    desc="Task lifecycle state",
  )
}

///|
/// One persisted task row plus its optimistic-lock revision and last writer.
/// `audit_note` is deliberately absent: write-only audit input never round-trips.
#derive(Debug, Eq)
pub(all) struct TaskItem {
  id : String
  title : String
  status : TaskStatus
  priority : Int32
  needs_review : Bool
  revision : Int32
  updated_by : String
  updated_at_ms : Double
}

///|
pub fn task_item_schema() -> @wb.Schema[TaskItem] {
  @wb.record(
    id => {
      title => {
        status => {
          priority => {
            needs_review => {
              revision => {
                updated_by => {
                  updated_at_ms => TaskItem::{
                    id,
                    title,
                    status,
                    priority,
                    needs_review,
                    revision,
                    updated_by,
                    updated_at_ms,
                  }
                }
              }
            }
          }
        }
      }
    },
    b => {
      b
      .req("id", task_id_schema(), v => v.id, desc="Server-assigned task id")
      .req(
        "title",
        task_title_schema(),
        v => v.title,
        desc="Short human-readable task title",
      )
      .req(
        "status",
        task_status_schema(),
        v => v.status,
        desc="Task lifecycle state",
      )
      .req(
        "priority",
        task_priority_schema(),
        v => v.priority,
        desc="Priority from 1 (highest) to 5 (lowest)",
      )
      .req(
        "needs_review",
        @wb.boolean(desc="Whether a human still has to review this task"),
        v => v.needs_review,
        desc="Whether a human still has to review this task",
      )
      .req(
        "revision",
        @wb.int(min=1, desc="Optimistic-lock revision"),
        v => v.revision,
        desc="Optimistic-lock revision, incremented by every accepted write",
      )
      .req(
        "updated_by",
        @wb.string(min_len=1, max_len=64, desc="Subject of the last writer"),
        v => v.updated_by,
        desc="Subject of the last writer (human-alice, agent-bot, agent-stdio, ...)",
      )
      .req(
        "updated_at_ms",
        @wb.double(min=0.0, desc="Unix epoch milliseconds of the last write"),
        v => v.updated_at_ms,
        desc="Unix epoch milliseconds of the last write",
      )
    },
    desc="A task row with its optimistic-lock revision",
  )
}

///|
pub fn task_id_schema() -> @wb.Schema[String] {
  @wb.string(min_len=3, max_len=64, trim=true, desc="Task identifier")
}

///|
pub fn task_title_schema() -> @wb.Schema[String] {
  @wb.string(min_len=3, max_len=120, trim=true, desc="Task title")
}

///|
pub fn task_priority_schema() -> @wb.Schema[Int32] {
  @wb.int(min=1, max=5, desc="Priority from 1 (highest) to 5 (lowest)")
}

///|
/// Marked secret on the schema itself as well as at each `secret=true` carrying
/// field, so the value stays `writeOnly` even if it is ever reused somewhere that
/// forgets the field-level flag. The server never stores or echoes it.
pub fn audit_note_schema() -> @wb.Schema[String] {
  @wb.string(
    min_len=1,
    max_len=500,
    desc="Write-only audit note recorded out of band; never stored on the task and never echoed back",
  ).secret()
}

///|
#derive(Debug, Eq)
pub(all) struct TaskListInput {
  status : TaskStatus?
  q : String?
}

///|
pub fn task_list_input_schema() -> @wb.Schema[TaskListInput] {
  @wb.record(
    status => q => TaskListInput::{ status, q, },
    b => {
      b
      .opt(
        "status",
        task_status_schema(),
        v => v.status,
        desc="Only return tasks in this state",
      )
      .opt(
        "q",
        @wb.string(min_len=1, max_len=120, trim=true, desc="Title substring"),
        v => v.q,
        desc="Case-insensitive substring filter over id and title",
      )
    },
    desc="Optional filters for the task list",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct TaskListOutput {
  items : Array[TaskItem]
}

///|
pub fn task_list_output_schema() -> @wb.Schema[TaskListOutput] {
  @wb.record(
    items => TaskListOutput::{ items, },
    b => {
      b.req(
        "items",
        @wb.array(task_item_schema()),
        v => v.items,
        desc="Matching tasks ordered by priority then id",
      )
    },
    desc="A page of tasks",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct TaskIdInput {
  id : String
}

///|
pub fn task_id_input_schema() -> @wb.Schema[TaskIdInput] {
  @wb.record(
    id => TaskIdInput::{ id, },
    b => b.req("id", task_id_schema(), v => v.id, desc="Task identifier"),
    desc="Addresses a single task by id",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct TaskCreateInput {
  title : String
  status : TaskStatus
  priority : Int32
  needs_review : Bool
  audit_note : String?
}

///|
pub fn task_create_input_schema() -> @wb.Schema[TaskCreateInput] {
  @wb.record(
    title => {
      status => {
        priority => {
          needs_review => {
            audit_note => TaskCreateInput::{
              title,
              status,
              priority,
              needs_review,
              audit_note,
            }
          }
        }
      }
    },
    b => {
      b
      .req(
        "title",
        task_title_schema(),
        v => v.title,
        desc="Short human-readable task title",
      )
      .req_default(
        "status",
        task_status_schema(),
        Open,
        v => v.status,
        desc="Initial lifecycle state (defaults to open)",
      )
      .req_default(
        "priority",
        task_priority_schema(),
        3,
        v => v.priority,
        desc="Priority from 1 (highest) to 5 (lowest), defaults to 3",
      )
      .req_default(
        "needs_review",
        @wb.boolean(desc="Whether a human still has to review this task"),
        false,
        v => v.needs_review,
        desc="Whether a human still has to review this task (defaults to false)",
      )
      .opt(
        "audit_note",
        audit_note_schema(),
        v => v.audit_note,
        desc="Write-only audit note; never stored on the task and never echoed back",
        secret=true,
      )
    },
    desc="Fields for a brand new task",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct TaskUpdateInput {
  id : String
  expected_revision : Int32
  title : String
  status : TaskStatus
  priority : Int32
  needs_review : Bool
  audit_note : String?
}

///|
pub fn task_update_input_schema() -> @wb.Schema[TaskUpdateInput] {
  @wb.record(
    id => {
      expected_revision => {
        title => {
          status => {
            priority => {
              needs_review => {
                audit_note => TaskUpdateInput::{
                  id,
                  expected_revision,
                  title,
                  status,
                  priority,
                  needs_review,
                  audit_note,
                }
              }
            }
          }
        }
      }
    },
    b => {
      b
      .req("id", task_id_schema(), v => v.id, desc="Task identifier")
      .req(
        "expected_revision",
        @wb.int(min=1, desc="Revision the caller last observed"),
        v => v.expected_revision,
        desc="Revision the caller last observed; a mismatch raises task.revision_conflict",
      )
      .req(
        "title",
        task_title_schema(),
        v => v.title,
        desc="Short human-readable task title",
      )
      .req(
        "status",
        task_status_schema(),
        v => v.status,
        desc="Task lifecycle state",
      )
      .req(
        "priority",
        task_priority_schema(),
        v => v.priority,
        desc="Priority from 1 (highest) to 5 (lowest)",
      )
      .req(
        "needs_review",
        @wb.boolean(desc="Whether a human still has to review this task"),
        v => v.needs_review,
        desc="Whether a human still has to review this task",
      )
      .opt(
        "audit_note",
        audit_note_schema(),
        v => v.audit_note,
        desc="Write-only audit note; never stored on the task and never echoed back",
        secret=true,
      )
    },
    desc="Full desired task state plus the revision the caller last observed",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct TaskDeleteInput {
  id : String
  expected_revision : Int32
}

///|
pub fn task_delete_input_schema() -> @wb.Schema[TaskDeleteInput] {
  @wb.record(
    id => expected_revision => TaskDeleteInput::{ id, expected_revision, },
    b => {
      b
      .req("id", task_id_schema(), v => v.id, desc="Task identifier")
      .req(
        "expected_revision",
        @wb.int(min=1, desc="Revision the caller last observed"),
        v => v.expected_revision,
        desc="Revision the caller last observed; a mismatch raises task.revision_conflict",
      )
    },
    desc="Addresses a task by id under optimistic-lock protection",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct TaskDeleteOutput {
  deleted_id : String
  final_revision : Int32
}

///|
pub fn task_delete_output_schema() -> @wb.Schema[TaskDeleteOutput] {
  @wb.record(
    deleted_id => {
      final_revision => TaskDeleteOutput::{ deleted_id, final_revision, }
    },
    b => {
      b
      .req(
        "deleted_id",
        task_id_schema(),
        v => v.deleted_id,
        desc="Id of the removed task",
      )
      .req(
        "final_revision",
        @wb.int(min=1, desc="Revision the task carried when it was removed"),
        v => v.final_revision,
        desc="Revision the task carried when it was removed",
      )
    },
    desc="Receipt of a removed task",
  )
}

///|
#derive(Debug, Eq)
pub(all) suberror TaskError {
  NotFound(id~ : String)
  RevisionConflict(id~ : String, expected~ : Int32, actual~ : Int32)
  ReviewPending(id~ : String)
  StorageUnavailable
}

///|
pub impl @wb.IntoFault for TaskError with fn fault(self) {
  match self {
    NotFound(id~) =>
      @wb.Fault::not_found(
        code="task.not_found",
        message="Task '\{id}' does not exist.",
        pointer="/id",
        hint="Call tasks_list to see which task ids exist.",
        suggested_ops=["tasks_list"],
      )
    RevisionConflict(id~, expected~, actual~) =>
      @wb.Fault::conflict(
        code="task.revision_conflict",
        message="Task '\{id}' is at revision \{actual}, not \{expected}.",
        pointer="/expected_revision",
        hint="Call tasks_get to read the current task, then retry with the new expected_revision and a fresh idempotency key.",
        suggested_ops=["tasks_get"],
      )
    ReviewPending(id~) =>
      @wb.Fault::validation(
        [
          {
            pointer: "/needs_review",
            code: "task.validation",
            message: "Task '\{id}' still needs review and cannot be marked done.",
          },
        ],
        code="task.validation",
        message="Task '\{id}' still needs review and cannot be marked done.",
        hint="Clear needs_review in the same write that sets status to done, or inspect the task with tasks_get.",
        suggested_ops=["tasks_get"],
      )
    StorageUnavailable =>
      @wb.Fault::transient(
        code="task.storage_unavailable",
        message="The SQLite task store is temporarily unavailable.",
        hint="Retry with the same Idempotency-Key and unchanged arguments.",
      )
  }
}

///|
fn sample_task() -> TaskItem {
  {
    id: "tsk_7a1c3f20",
    title: "Draft the Q1 launch checklist",
    status: InProgress,
    priority: 2,
    needs_review: true,
    revision: 1,
    updated_by: "human-alice",
    updated_at_ms: 1766000000000.0,
  }
}

///|
pub fn tasks_list_spec() -> @wb.OpSpec[TaskListInput, TaskListOutput, TaskError] {
  @wb.OpSpec::new(
    name="tasks_list",
    toolset="tasks",
    summary="List tasks with optional status and keyword filters",
    effect=ReadOnly,
    idempotent=true,
    input=task_list_input_schema(),
    output=task_list_output_schema(),
    http=@wb.HttpBind::new(Get, "/tasks"),
    mcp=@wb.McpBind::default(title="List tasks"),
    input_samples=[{ status: Some(Done), q: Some("launch"), }],
    output_samples=[{ items: [sample_task()], }],
    error_samples=[StorageUnavailable],
  )
}

///|
pub fn tasks_get_spec() -> @wb.OpSpec[TaskIdInput, TaskItem, TaskError] {
  @wb.OpSpec::new(
    name="tasks_get",
    toolset="tasks",
    summary="Read a single task and its current revision by id",
    effect=ReadOnly,
    idempotent=true,
    input=task_id_input_schema(),
    output=task_item_schema(),
    http=@wb.HttpBind::new(Get, "/tasks/{id}"),
    mcp=@wb.McpBind::default(title="Get task"),
    input_samples=[{ id: "tsk_7a1c3f20", }],
    output_samples=[sample_task()],
    error_samples=[NotFound(id="tsk_missing"), StorageUnavailable],
  )
}

///|
pub fn tasks_create_spec() -> @wb.OpSpec[TaskCreateInput, TaskItem, TaskError] {
  @wb.OpSpec::new(
    name="tasks_create",
    toolset="tasks",
    summary="Create a task (requires an idempotency key)",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=task_create_input_schema(),
    output=task_item_schema(),
    http=@wb.HttpBind::new(Post, "/tasks", success_status=201),
    mcp=@wb.McpBind::default(title="Create task"),
    input_samples=[
      {
        title: "Draft the Q1 launch checklist",
        status: InProgress,
        priority: 2,
        needs_review: true,
        audit_note: Some("opened from the macOS workbench"),
      },
    ],
    output_samples=[sample_task()],
    error_samples=[ReviewPending(id="tsk_7a1c3f20"), StorageUnavailable],
    reconcile_ops=["tasks_list"],
  )
}

///|
pub fn tasks_update_spec() -> @wb.OpSpec[TaskUpdateInput, TaskItem, TaskError] {
  @wb.OpSpec::new(
    name="tasks_update",
    toolset="tasks",
    summary="Replace a task's fields under optimistic locking (requires an idempotency key)",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=task_update_input_schema(),
    output=task_item_schema(),
    http=@wb.HttpBind::new(Patch, "/tasks/{id}"),
    mcp=@wb.McpBind::default(title="Update task"),
    input_samples=[
      {
        id: "tsk_7a1c3f20",
        expected_revision: 1,
        title: "Ship the Q1 launch checklist",
        status: Blocked,
        priority: 4,
        needs_review: false,
        audit_note: Some("blocked on legal review"),
      },
    ],
    output_samples=[
      {
        id: "tsk_7a1c3f20",
        title: "Ship the Q1 launch checklist",
        status: Blocked,
        priority: 4,
        needs_review: false,
        revision: 2,
        updated_by: "agent-stdio",
        updated_at_ms: 1766000123000.0,
      },
    ],
    error_samples=[
      NotFound(id="tsk_missing"),
      RevisionConflict(id="tsk_7a1c3f20", expected=1, actual=2),
      ReviewPending(id="tsk_7a1c3f20"),
      StorageUnavailable,
    ],
    reconcile_ops=["tasks_get", "tasks_list"],
    revision_pointer="/expected_revision",
  )
}

///|
pub fn tasks_delete_spec() -> @wb.OpSpec[
  TaskDeleteInput,
  TaskDeleteOutput,
  TaskError,
] {
  @wb.OpSpec::new(
    name="tasks_delete",
    toolset="tasks",
    summary="Delete a task under optimistic locking (requires an idempotency key)",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=task_delete_input_schema(),
    output=task_delete_output_schema(),
    http=@wb.HttpBind::new(Delete, "/tasks/{id}"),
    mcp=@wb.McpBind::default(title="Delete task"),
    input_samples=[{ id: "tsk_9b2d4e81", expected_revision: 3, }],
    output_samples=[{ deleted_id: "tsk_9b2d4e81", final_revision: 3, }],
    error_samples=[
      NotFound(id="tsk_missing"),
      RevisionConflict(id="tsk_9b2d4e81", expected=3, actual=4),
      StorageUnavailable,
    ],
    reconcile_ops=["tasks_get", "tasks_list"],
    revision_pointer="/expected_revision",
  )
}

///|
/// The five operations registered under the same scope split the server uses
/// (`tasks:read` / `tasks:write`). The handlers are never invoked: this app
/// exists for strict verification and for exporting the `Contract IR`, both of
/// which only need the registry.
pub fn contract_app() -> @wb.App[Unit] {
  let app : @wb.App[Unit] = @wb.App::new()
  let read = @wb.Policy::require_scopes(["tasks:read"])
  let write = @wb.Policy::require_scopes(["tasks:write"])
  app.add(
    @wb.bind(tasks_list_spec(), read, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_get_spec(), read, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_create_spec(), write, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_update_spec(), write, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app.add(
    @wb.bind(tasks_delete_spec(), write, (_cap, _input) => {
      raise TaskError::StorageUnavailable
    }),
  )
  app
}

///|
/// Discovery is filtered by `Access`, so an anonymous export would silently drop
/// every operation. This principal holds every scope `contract_app` declares.
pub fn contract_principal() -> @wb.Principal {
  @wb.Principal::from_stdio_launcher(
    subject="contract-ir-exporter",
    tenant="local",
    scopes=["tasks:read", "tasks:write"],
  )
}

///|
pub fn contract_discovery_config() -> @wb.DiscoveryConfig {
  @wb.DiscoveryConfig::new(
    title="TaskDesk",
    version="0.1.0",
    description="Persistent SQLite task desk for humans and agents: REST, Streamable HTTP MCP, STDIO MCP and a cross-process SSE change stream.",
  )
}
