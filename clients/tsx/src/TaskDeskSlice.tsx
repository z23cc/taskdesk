import {
  Box, Button, Field, SecretField, Show, Text, VirtualList,
  createSignal, openForm, readFormStatus, resolveFrozen, submitForm,
} from "@nativebit/tsx";

// One source for both hosts: macOS runs it in QuickJS-NG, the Web in the
// browser's own engine. Rows, form values and the secret never enter this
// file: the host feeds the list from `tasks_list` and owns every field buffer.
export function TaskDeskSlice() {
  const [selectedId, setSelectedId] = createSignal("");
  // The task the form edits: "" when the selected row has none behind it.
  const [taskId, setTaskId] = createSignal("");
  const [stress, setStress] = createSignal(false);
  // The host retargets this form to the selected task; the seed stays empty.
  const edit = openForm("tasks_update", "", {});

  return (
    <Box layout="row-split" styleId={20}>
      <Box layout="list-pane" styleId={21}>
        <Button action="toggle_stress" styleId={22}
          label={() => stress() ? "Live tasks" : "100k stress"}
          onAction={() => setStress(!stress())} />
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
            // A write in flight or frozen pins the form to its task; the pane
            // must not name another one, or a save would go to the old task.
            const status = readFormStatus(edit);
            if (status.in_flight || status.has_frozen) return;
            // A stress row has no task: the host clears the form for it, so
            // a draft with edits keeps the selection where it is instead.
            if (stress() && (status.dirty || status.secret_has_value || status.has_conflict)) return;
            setSelectedId(rowKey);
            setTaskId(stress() ? "" : rowKey);
          }} />
      </Box>
      <Box layout="detail-pane" styleId={23}>
        <Text styleId={24} text={() => taskId() !== "" ? taskId()
          : selectedId() === "" ? "Select a task" : selectedId() + " · no task to edit"} />
        <Text styleId={25} text="Title" />
        <Field form={edit} pointer="/title" widget="text" />
        <Text styleId={25} text="Status" />
        <Field form={edit} pointer="/status" widget="enum" />
        <Text styleId={25} text="Priority" />
        <Field form={edit} pointer="/priority" widget="stepper" />
        <Text styleId={25} text="Needs review" />
        <Field form={edit} pointer="/needs_review" widget="checkbox" />
        <Text styleId={25} text="Audit note" />
        <SecretField form={edit} pointer="/audit_note" />
        <Button action="submit_edit" styleId={22} label="Save Task"
          onAction={() => {
            // A form on no task has nothing to save; the host refuses it too.
            if (taskId() !== "") submitForm(edit);
          }} />
        <Show when="has_conflict" form={edit}>
          <Text styleId={26} text="The task changed on the server." />
          <Button action="conflict_reload" styleId={22} label="Reload Server" />
          <Button action="conflict_keep" styleId={22} label="Rebase & Keep Mine" />
        </Show>
        <Show when="has_frozen" form={edit}>
          <Text styleId={26} text="The last save has an unknown outcome." />
          <Button action="replay_frozen" styleId={22} label="Replay Same Key" />
          <Button action="reconcile_frozen" styleId={22} label="Reconcile Read" />
          <Button action="mark_reconciled" styleId={22} label="Mark Reconciled"
            onAction={() => resolveFrozen(readFormStatus(edit).frozen_intent_h, "mark_reconciled")} />
          <Button action="abandon_frozen" styleId={22} label="Abandon"
            onAction={() => resolveFrozen(readFormStatus(edit).frozen_intent_h, "abandon")} />
        </Show>
      </Box>
    </Box>
  );
}
