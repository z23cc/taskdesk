import {
  Box, Button, Field, FocusScope, Keymap, SecretField, Show, Text, VirtualList,
  createSignal, openForm, readFormStatus, resolveConflict, resolveFrozen, submitForm,
} from "@nativebit/tsx";

// One source for both hosts: macOS runs it in QuickJS-NG, the Web in the
// browser's own engine. The host feeds the task list and owns every field buffer.
export function TaskDeskSlice() {
  const [selectedId, setSelectedId] = createSignal("");
  const [stress, setStress] = createSignal(false);
  const [listFocus, setListFocus] = createSignal(0);
  const [detailFocus, setDetailFocus] = createSignal(0);
  const [paletteOpen, setPaletteOpen] = createSignal(false);
  const [command, setCommand] = createSignal(0);
  // The host retargets this form to the selected task; the seed stays empty.
  const edit = openForm("tasks_update", "", {});
  const palette = openForm("command_palette", "", {});
  const commands = ["Save Task", "Focus task list", "Focus task details"];
  // Alternate the pane and its first control's scope to request focus even
  // when the user clicked out of the pane since the last shortcut.
  const focusList = () => setListFocus(listFocus() + 1);
  const focusDetail = () => setDetailFocus(detailFocus() + 1);
  const save = () => submitForm(edit);

  return [
    <Keymap bindings={{ "Mod+S": "submit_edit", "Mod+K": "open_palette", F6: "focus_detail" }} />,
    <Box layout="row-split" styleId={20}>
      <FocusScope layout="list-pane" styleId={21} autoFocus={() => listFocus() % 2 === 1}>
        <Keymap bindings={{ F6: "focus_detail" }} onAction={focusDetail} />
        <FocusScope autoFocus={() => listFocus() > 0 && listFocus() % 2 === 0}>
          <Button action="toggle_stress" styleId={22}
            label={() => stress() ? "Live tasks" : "100k stress"}
            onAction={() => setStress(!stress())} />
        </FocusScope>
        <VirtualList id="task_list" templateId="task_row" rowHeight={44} viewportHeight={440}
          styleId={1} selectedStyleId={2} source={stress} selected={selectedId}
          rowTemplate={{
            primary: { kind: "text", field: "title", styleId: 10 },
            meta: { kind: "text", field: "status", styleId: 11 },
            priority: { kind: "badge", field: "priority", prefix: "P", styleId: 12 },
            reviewBadge: { kind: "bool_badge", field: "needs_review", trueLabel: "REVIEW", styleId: 13 },
            onClickAction: "select_task",
          }}
          onAction={(action, rowKey) => {
            if (action !== "select_task") return;
            // The host refuses the same selections and keeps the form on its
            // task: a write in flight or frozen pins it, and a stress row has
            // no task, so a draft with edits keeps the selection where it is.
            const status = readFormStatus(edit);
            if (status.in_flight || status.has_frozen) return;
            if (stress() && (status.dirty || status.secret_has_value || status.has_conflict)) return;
            setSelectedId(rowKey);
          }} />
        <Button action="open_palette" styleId={22} label="Commands"
          onAction={() => { setCommand(0); setPaletteOpen(true); }} />
      </FocusScope>
      <FocusScope layout="detail-pane" styleId={23} autoFocus={() => detailFocus() % 2 === 1}>
        <Keymap bindings={{ F6: "focus_list" }} onAction={focusList} />
        {/* The host owns this title (style 24) and names the task the form
            edits; script only mounts it. */}
        <Text styleId={24} text="Select a task" />
        <Text styleId={25} text="Title" />
        <FocusScope autoFocus={() => detailFocus() > 0 && detailFocus() % 2 === 0}>
          <Field form={edit} pointer="/title" widget="text" />
        </FocusScope>
        <Text styleId={25} text="Status" />
        <Field form={edit} pointer="/status" widget="enum" />
        <Text styleId={25} text="Priority" />
        <Field form={edit} pointer="/priority" widget="stepper" />
        <Text styleId={25} text="Needs review" />
        <Field form={edit} pointer="/needs_review" widget="checkbox" />
        <Text styleId={25} text="Audit note" />
        <SecretField form={edit} pointer="/audit_note" />
        <Button action="submit_edit" styleId={22} label="Save Task" onAction={save} />
        <Show when="has_conflict" form={edit}>
          <Text styleId={26} text="The task changed on the server." />
          <Button action="conflict_reload" styleId={22} label="Reload Server"
            onAction={() => resolveConflict(edit, "reload")} />
          <Button action="conflict_keep" styleId={22} label="Rebase & Keep Mine"
            onAction={() => resolveConflict(edit, "rebase_keep")} />
        </Show>
        <Show when="has_frozen" form={edit}>
          <Text styleId={26} text="The last save has an unknown outcome." />
          <Button action="replay_frozen" styleId={22} label="Replay Same Key"
            onAction={() => resolveFrozen(readFormStatus(edit).frozen_intent_h, "replay_same_key")} />
          <Button action="reconcile_frozen" styleId={22} label="Reconcile Read"
            onAction={() => resolveFrozen(readFormStatus(edit).frozen_intent_h, "reconcile_read")} />
          <Button action="mark_reconciled" styleId={22} label="Mark Reconciled"
            onAction={() => resolveFrozen(readFormStatus(edit).frozen_intent_h, "mark_reconciled")} />
          <Button action="abandon_frozen" styleId={22} label="Abandon"
            onAction={() => resolveFrozen(readFormStatus(edit).frozen_intent_h, "abandon")} />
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
          <Field form={palette} pointer="/query" />
          <Text styleId={25} text="Tab to commands, then ↑ or ↓ to select" />
          <Button action="run_palette" styleId={22} label={() => "Run " + commands[command()]} />
          <FocusScope>
            <Keymap bindings={{ Enter: "close_palette" }} />
            <Button action="close_palette" styleId={22} label="Close" />
          </FocusScope>
        </FocusScope>
      </Show>
    </Box>,
  ];
}
