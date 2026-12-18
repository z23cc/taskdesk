import {
  Box, Button, Field, FocusScope, Keymap, SecretField, Show, Text, VirtualList,
  createSignal, openForm, resolveConflict, submitForm,
} from "@nativebit/tsx";

// One source for both hosts: macOS runs it in QuickJS-NG, the Web in the
// browser's own engine. The host feeds the task list and owns every field buffer.
export function TaskDeskSlice() {
  const [stress, setStress] = createSignal(false);
  const [listFocus, setListFocus] = createSignal(0);
  const [detailFocus, setDetailFocus] = createSignal(0);
  const [paletteOpen, setPaletteOpen] = createSignal(false);
  const [receiptsOpen, setReceiptsOpen] = createSignal(false);
  const [command, setCommand] = createSignal(0);
  // The host retargets this form to the selected task; the seed stays empty.
  const edit = openForm("tasks_update", "", {});
  const palette = openForm("command_palette", "", {});
  const create = openForm("tasks_create", "", {});
  const search = openForm("task_search", "", {});
  openForm("tasks_delete", "", {});
  const handledByHost = () => {};
  const commands = ["Save Task", "Focus task list", "Focus task details"];
  // Alternate the pane and its first control's scope to request focus even
  // when the user clicked out of the pane since the last shortcut.
  const focusList = () => setListFocus(listFocus() + 1);
  const focusDetail = () => setDetailFocus(detailFocus() + 1);
  const save = () => submitForm(edit);

  return [
    <Keymap bindings={{ "Mod+S": "submit_edit", "Mod+K": "open_palette", F6: "focus_detail" }} />,
    <Box styleId={30}>
      <Box styleId={29}>
        <Button action="refresh_tasks" styleId={22} label="Refresh" onAction={handledByHost} />
        <Button action="new_task" styleId={22} label="+ New Task" onAction={handledByHost} />
        <Button action="copy_mcp" styleId={39} label="Copy STDIO MCP Cmd" onAction={handledByHost} />
        <Button action="toggle_theme" styleId={38} label="Dark" onAction={handledByHost} />
      </Box>
      <Box layout="row-split" styleId={20}>
        <FocusScope layout="list-pane" styleId={21} autoFocus={() => listFocus() % 2 === 1}>
          <Keymap bindings={{ F6: "focus_detail" }} onAction={focusDetail} />
          <FocusScope autoFocus={() => listFocus() > 0 && listFocus() % 2 === 0}>
            <Button action="toggle_stress" styleId={22}
              label={() => stress() ? "Live tasks" : "100k stress"}
              onAction={() => setStress(!stress())} />
          </FocusScope>
          <Text styleId={51} text="Search title or ID" />
          <Field form={search} pointer="/query" styleId={40} />
          <Box styleId={36}>
            <Button action="filter_all" styleId={45} label="All" onAction={handledByHost} />
            <Button action="filter_open" styleId={46} label="Open" onAction={handledByHost} />
            <Button action="filter_in_progress" styleId={47} label="In Progress" onAction={handledByHost} />
            <Button action="filter_blocked" styleId={48} label="Blocked" onAction={handledByHost} />
            <Button action="filter_done" styleId={49} label="Done" onAction={handledByHost} />
          </Box>
          <VirtualList id="task_list" templateId="task_row" rowHeight={44}
            styleId={1} selectedStyleId={2} source={stress}
            rowTemplate={{
              primary: { kind: "text", field: "title", styleId: 10 },
              meta: { kind: "text", field: "status", styleId: 11 },
              priority: { kind: "badge", field: "priority", prefix: "P", styleId: 12 },
              reviewBadge: { kind: "bool_badge", field: "needs_review", trueLabel: "REVIEW", styleId: 13 },
              onClickAction: "select_task",
            }}
            onAction={handledByHost} />
          <Button action="open_palette" styleId={22} label="Commands"
            onAction={() => { setCommand(0); setPaletteOpen(true); }} />
        </FocusScope>
        <FocusScope layout="detail-pane" styleId={23} autoFocus={() => detailFocus() % 2 === 1}>
          <Keymap bindings={{ F6: "focus_list" }} onAction={focusList} />
          <Box styleId={31}>
            {/* The host owns this title (style 24) and names the task the form
                edits; script only mounts it. */}
            <Text styleId={24} text="Select a task" />
            <Text styleId={52} text="" />
            <Text styleId={25} text="Title" />
            <FocusScope autoFocus={() => detailFocus() > 0 && detailFocus() % 2 === 0}>
              <Field form={edit} styleId={40} pointer="/title" widget="text" />
            </FocusScope>
            <Show styleId={70} when={false}>
              <Text styleId={70} text="Use 3 to 120 characters." />
            </Show>
            <Text styleId={25} text="Status" />
            <Field form={edit} styleId={40} pointer="/status" widget="enum" />
            <Show styleId={71} when={false}>
              <Text styleId={71} text="Choose a valid status." />
            </Show>
            <Text styleId={25} text="Priority" />
            <Field form={edit} styleId={40} pointer="/priority" widget="stepper" />
            <Show styleId={72} when={false}>
              <Text styleId={72} text="Choose a priority from 1 to 5." />
            </Show>
            <Text styleId={25} text="Needs review" />
            <Field form={edit} styleId={40} pointer="/needs_review" widget="checkbox" />
            <Show styleId={73} when={false}>
              <Text styleId={73} text="Clear Needs review before marking this task Done." />
            </Show>
            <Text styleId={25} text="Audit note" />
            <SecretField form={edit} styleId={40} pointer="/audit_note" />
            <Show styleId={74} when={false}>
              <Text styleId={74} text="Use 1 to 500 characters for the audit note." />
            </Show>
            <Button action="submit_edit" styleId={43} label="Save Task" onAction={save} />
            <Box styleId={34}>
              <Button action="ask_delete" styleId={42} label="Delete Task" onAction={handledByHost} />
            </Box>
            <Box styleId={33}>
              <Button action="confirm_delete" styleId={22} label="Confirm Delete" onAction={handledByHost} />
              <Button action="cancel_delete" styleId={22} label="Cancel" onAction={handledByHost} />
            </Box>
            <Text styleId={53} text="Task removed. Copy your edits before discarding." />
            <Button action="discard_draft" styleId={54} label="Discard Draft" onAction={handledByHost} />
            <Text styleId={55} text="The server task changed." />
            <Box styleId={66}>
              <Button action="conflict_reload" styleId={62} label="Reload Server"
                onAction={() => resolveConflict(edit, "reload")} />
              <Button action="conflict_keep" styleId={63} label="Rebase & Keep Mine"
                onAction={() => resolveConflict(edit, "rebase_keep")} />
              <Button action="retry_conflict" styleId={56} label="Retry Refresh" onAction={handledByHost} />
              <Button action="cancel_conflict" styleId={57} label="Cancel Conflict" onAction={handledByHost} />
            </Box>
          </Box>
          <Box styleId={32}>
            <Text styleId={25} text="New Task (POST /tasks)" />
            <Text styleId={25} text="Title (3–120 characters)" />
            <Field form={create} pointer="/title" widget="text" styleId={40} />
            <Show styleId={75} when={false}>
              <Text styleId={75} text="Use 3 to 120 characters." />
            </Show>
            <Text styleId={25} text="Initial status" />
            <Field form={create} pointer="/status" widget="enum" styleId={40} />
            <Show styleId={76} when={false}>
              <Text styleId={76} text="Choose a valid status." />
            </Show>
            <Text styleId={25} text="Priority (1 highest, 5 lowest)" />
            <Field form={create} pointer="/priority" widget="stepper" styleId={40} />
            <Show styleId={77} when={false}>
              <Text styleId={77} text="Choose a priority from 1 to 5." />
            </Show>
            <Text styleId={25} text="Needs human review" />
            <Field form={create} pointer="/needs_review" widget="checkbox" styleId={40} />
            <Show styleId={78} when={false}>
              <Text styleId={78} text="Clear Needs review before marking this task Done." />
            </Show>
            <Text styleId={25} text="Audit note (write-only)" />
            <SecretField form={create} pointer="/audit_note" styleId={40} />
            <Show styleId={79} when={false}>
              <Text styleId={79} text="Use 1 to 500 characters for the audit note." />
            </Show>
            <Button action="submit_create" styleId={44} label="Create Task (POST)" onAction={handledByHost} />
            <Button action="back_to_edit" styleId={22} label="Back to Edit" onAction={handledByHost} />
          </Box>
          <Box styleId={64}>
            <Text styleId={65} text="Write outcome unknown." />
            <Button action="replay_frozen" styleId={61} label="Replay Same Key" onAction={handledByHost} />
            <Button action="reconcile_frozen" styleId={22} label="Reconcile Read" onAction={handledByHost} />
            <Button action="mark_reconciled" styleId={22} label="Mark Reconciled" onAction={handledByHost} />
            <Button action="abandon_frozen" styleId={22} label="Abandon" onAction={handledByHost} />
          </Box>
          <Button action="toggle_receipts" styleId={22} label="Receipts"
            onAction={() => setReceiptsOpen(!receiptsOpen())} />
          <Show when={receiptsOpen}>
            <Text styleId={58} text="No receipts yet" />
            <Box styleId={36}>
              <Button action="receipt_older" styleId={22} label="Older Receipt" onAction={handledByHost} />
              <Button action="receipt_newer" styleId={22} label="Newer Receipt" onAction={handledByHost} />
            </Box>
          </Show>
        </FocusScope>
        <Show when={paletteOpen}>
          <FocusScope layout="command-palette" styleId={28} trap autoFocus restoreFocus>
            <Keymap bindings={{
              Escape: "close_palette", Enter: "run_palette",
              Up: "previous_command", Down: "next_command",
            }} onAction={(action) => {
              if (action === "previous_command" || action === "next_command") {
                const step = action === "next_command" ? 1 : commands.length - 1;
                setCommand((command() + step) % commands.length);
                return;
              }
              setPaletteOpen(false);
              if (action === "run_palette") {
                if (command() === 0) save();
                else if (command() === 1) focusList();
                else focusDetail();
              }
            }} />
            <Text text="Command palette" />
            <Text styleId={25} text="Command input" />
            <Field form={palette} pointer="/query" styleId={40} />
            <Text styleId={25} text="Tab to commands, then ↑ or ↓ to select" />
            <Button action="run_palette" styleId={22} label={() => "Run " + commands[command()]} />
            <FocusScope>
              <Keymap bindings={{ Enter: "close_palette" }} />
              <Button action="close_palette" styleId={22} label="Close" />
            </FocusScope>
          </FocusScope>
        </Show>
      </Box>
      <Text styleId={37} text="" />
    </Box>,
  ];
}
