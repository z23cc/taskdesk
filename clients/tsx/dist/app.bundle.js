globalThis.__nbRowTemplatesJson = "{\n  \"version\": 1,\n  \"contract_version\": \"TaskDesk@0.1.0\",\n  \"templates\": [\n    {\n      \"id\": \"task_row\",\n      \"row_height_pt\": 44,\n      \"style_id\": 1,\n      \"selected_style_id\": 2,\n      \"on_click_action\": \"select_task\",\n      \"slots\": [\n        {\n          \"slot_id\": \"primary\",\n          \"field\": \"title\",\n          \"style_id\": 10,\n          \"kind\": \"text\",\n          \"fallback\": \"\"\n        },\n        {\n          \"slot_id\": \"meta\",\n          \"field\": \"status\",\n          \"style_id\": 11,\n          \"kind\": \"text\",\n          \"fallback\": \"\"\n        },\n        {\n          \"slot_id\": \"priority\",\n          \"field\": \"priority\",\n          \"style_id\": 12,\n          \"kind\": \"badge\",\n          \"prefix\": \"P\",\n          \"fallback\": \"\"\n        },\n        {\n          \"slot_id\": \"reviewBadge\",\n          \"field\": \"needs_review\",\n          \"style_id\": 13,\n          \"kind\": \"bool_badge\",\n          \"true_label\": \"REVIEW\",\n          \"false_label\": \"\"\n        }\n      ]\n    }\n  ],\n  \"keymaps\": [\n    {\n      \"id\": \"km_188db2d9\",\n      \"bindings\": [\n        {\n          \"key\": \"Mod+S\",\n          \"action\": \"submit_edit\"\n        },\n        {\n          \"key\": \"Mod+K\",\n          \"action\": \"open_palette\"\n        },\n        {\n          \"key\": \"F6\",\n          \"action\": \"focus_detail\"\n        }\n      ]\n    },\n    {\n      \"id\": \"km_3abc416e\",\n      \"bindings\": [\n        {\n          \"key\": \"Escape\",\n          \"action\": \"close_palette\"\n        },\n        {\n          \"key\": \"Enter\",\n          \"action\": \"run_palette\"\n        },\n        {\n          \"key\": \"Up\",\n          \"action\": \"previous_command\"\n        },\n        {\n          \"key\": \"Down\",\n          \"action\": \"next_command\"\n        }\n      ]\n    },\n    {\n      \"id\": \"km_8eb4f9bb\",\n      \"bindings\": [\n        {\n          \"key\": \"F6\",\n          \"action\": \"focus_list\"\n        }\n      ]\n    },\n    {\n      \"id\": \"km_ca18ef9e\",\n      \"bindings\": [\n        {\n          \"key\": \"Enter\",\n          \"action\": \"close_palette\"\n        }\n      ]\n    },\n    {\n      \"id\": \"km_cfc8a4a8\",\n      \"bindings\": [\n        {\n          \"key\": \"F6\",\n          \"action\": \"focus_detail\"\n        }\n      ]\n    }\n  ]\n}\n";
// nbtsx-runtime:runtime.ts
class HostFailure {
  code;
  constructor(code) {
    this.code = code;
  }
}
var activeScope;
var activeEffect;
var activeHost;
var phase;
function check(status) {
  if (!Number.isInteger(status) || status > 0)
    throw new HostFailure(-3);
  if (status < 0)
    throw new HostFailure(status);
}
function handle(value) {
  if (!Number.isInteger(value) || value > 2147483647 || value === 0)
    throw new HostFailure(-3);
  if (value < 0)
    throw new HostFailure(value);
  return value;
}
function code(error) {
  return error instanceof HostFailure ? error.code : -3;
}
function current() {
  if (!activeHost || !activeScope)
    throw new HostFailure(-1);
  return { host: activeHost, scope: activeScope };
}
function detach(effect) {
  for (const subscribers of effect.subscriptions)
    subscribers.delete(effect);
  effect.subscriptions.clear();
}
function bind(scope, apply) {
  const effect = {
    subscriptions: new Set,
    invalidate() {
      scope.dirty.add(effect);
    },
    run() {
      detach(effect);
      const previous = activeEffect;
      activeEffect = effect;
      try {
        apply();
      } finally {
        activeEffect = previous;
      }
    }
  };
  scope.effects.add(effect);
  effect.run();
  return effect;
}
function createSignal(initial) {
  let value = initial;
  const subscribers = new Set;
  return [
    () => {
      if (activeEffect) {
        subscribers.add(activeEffect);
        activeEffect.subscriptions.add(subscribers);
      }
      return value;
    },
    (next) => {
      if (Object.is(value, next))
        return;
      value = next;
      for (const effect of subscribers)
        effect.invalidate();
    }
  ];
}
function openForm(operation, baseRevision, seed) {
  const { host, scope } = current();
  if (phase !== "mount")
    throw new HostFailure(-3);
  const form = { operation, handle: handle(host.nb_rt_open_form(operation, baseRevision, JSON.stringify(seed))) };
  scope.forms.add(form);
  return form;
}
var conflictCodes = { reload: 1, rebase_keep: 2, cancel: 3 };
var frozenCodes = { replay_same_key: 1, reconcile_read: 2, mark_reconciled: 3, abandon: 4 };
var widgetCodes = { text: 1, enum: 2, stepper: 3, checkbox: 4, multiline: 5 };
function actionContext() {
  if (phase !== "action")
    throw new HostFailure(-2);
  return current();
}
function submitForm(form) {
  const { host, scope } = actionContext();
  if (!scope.forms.has(form))
    throw new HostFailure(-1);
  check(host.nb_rt_submit_form(form.handle));
}
function resolveConflict(form, action) {
  const { host, scope } = actionContext();
  if (!scope.forms.has(form))
    throw new HostFailure(-1);
  check(host.nb_rt_resolve_conflict(form.handle, conflictCodes[action]));
}
function resolveFrozen(intent, action) {
  check(actionContext().host.nb_rt_resolve_frozen(intent, frozenCodes[action]));
}
function jsx(tag, props, ...children) {
  return { tag, props, children };
}
function read(value) {
  return typeof value === "function" ? value() : value;
}
function valueBinding(scope, source, apply) {
  if (typeof source !== "function") {
    apply(source);
    return;
  }
  let last;
  let initialized = false;
  bind(scope, () => {
    const next = read(source);
    if (!initialized || !Object.is(last, next)) {
      apply(next);
      initialized = true;
      last = next;
    }
  });
}
function mountValue(scope, source, update) {
  let initial;
  let mounted = false;
  valueBinding(scope, source, (value) => {
    if (mounted)
      update(value);
    else
      initial = value;
  });
  mounted = true;
  return initial;
}
function implicitForm(scope) {
  if (scope.forms.size !== 1)
    throw new HostFailure(-3);
  return scope.forms.values().next().value;
}
function readFormStatus(form) {
  const { host, scope } = current();
  if (!scope.forms.has(form))
    throw new HostFailure(-1);
  const parsed = JSON.parse(host.nb_rt_form_status_json(form.handle));
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed))
    throw new HostFailure(-3);
  const raw = parsed;
  if (typeof raw.error === "number")
    check(raw.error);
  const intent = raw.frozen_intent_h;
  const errors = Array.isArray(raw.field_errors) ? raw.field_errors : [];
  const fieldErrors = [];
  for (const entry of errors) {
    if (!entry || typeof entry !== "object")
      continue;
    const { pointer, code } = entry;
    if (typeof pointer === "string" && /^(?:\/(?:[^~\/]|~[01])*)*$/u.test(pointer) && typeof code === "string" && /^[a-zA-Z0-9_.:-]{1,128}$/u.test(code)) {
      fieldErrors.push({ pointer, code });
    }
  }
  return {
    dirty: raw.dirty === true,
    in_flight: raw.in_flight === true,
    has_conflict: raw.has_conflict === true,
    has_frozen: raw.has_frozen === true,
    frozen_intent_h: typeof intent === "number" && Number.isInteger(intent) && intent > 0 && intent <= 2147483647 ? intent : 0,
    frozen_key_masked: typeof raw.frozen_key_masked === "string" ? raw.frozen_key_masked : "",
    field_errors: fieldErrors,
    secret_has_value: raw.secret_has_value === true
  };
}
var shorthands = new Set([
  "submit_edit",
  "conflict_reload",
  "conflict_keep",
  "conflict_cancel",
  "replay_frozen",
  "reconcile_frozen"
]);
function shorthand(action) {
  return () => {
    const { scope } = actionContext();
    switch (action) {
      case "submit_edit":
        submitForm(implicitForm(scope));
        break;
      case "conflict_reload":
        resolveConflict(implicitForm(scope), "reload");
        break;
      case "conflict_keep":
        resolveConflict(implicitForm(scope), "rebase_keep");
        break;
      case "conflict_cancel":
        resolveConflict(implicitForm(scope), "cancel");
        break;
      case "replay_frozen":
        resolveFrozen(readFormStatus(implicitForm(scope)).frozen_intent_h, "replay_same_key");
        break;
      case "reconcile_frozen":
        resolveFrozen(readFormStatus(implicitForm(scope)).frozen_intent_h, "reconcile_read");
        break;
    }
  };
}
function fieldForm(scope, props) {
  if (typeof props.form === "object" && scope.forms.has(props.form))
    return props.form;
  if (typeof props.form !== "string" || !props.__nbOperation)
    throw new HostFailure(-3);
  const existing = scope.namedForms.get(props.form);
  if (existing) {
    if (existing.operation !== props.__nbOperation)
      throw new HostFailure(-3);
    return existing;
  }
  const form = openForm(props.__nbOperation, "", {});
  scope.namedForms.set(props.form, form);
  return form;
}
function show(scope, host, node, when, target) {
  const visible = (value) => check(host.nb_rt_set_visible(node, Number(value)));
  if (typeof when !== "string") {
    valueBinding(scope, when, visible);
    return;
  }
  let last;
  scope.statusEffects.add(() => {
    const form = typeof target === "string" ? scope.namedForms.get(target) : target;
    if (target !== undefined && !form)
      throw new HostFailure(-3);
    let value = false;
    for (const candidate of form ? [form] : scope.forms) {
      if (readFormStatus(candidate)[when]) {
        value = true;
        break;
      }
    }
    if (value !== last) {
      visible(value);
      last = value;
    }
  });
}
function keyPair(scope, key) {
  if (key === undefined)
    return [++scope.nextKey | 0, 0];
  const text = String(key);
  let lo = 2166136261;
  let hi = 5381;
  for (let i = 0;i < text.length; i++) {
    lo = Math.imul(lo ^ text.charCodeAt(i), 16777619);
    hi = Math.imul(hi, 33) ^ text.charCodeAt(i);
  }
  return [lo | 0, hi | 0 || 1];
}
function textChildren(child) {
  if (child == null || typeof child === "boolean")
    return "";
  if (typeof child === "string" || typeof child === "number")
    return String(child);
  if (Array.isArray(child))
    return child.map(textChildren).join("");
  throw new HostFailure(-3);
}
function mountTree(child, root, parent, tables) {
  const { host, scope } = current();
  if (child == null || typeof child === "boolean")
    return;
  if (typeof child === "string" || typeof child === "number") {
    const [lo, hi] = keyPair(scope, undefined);
    handle(host.nb_rt_create_text(root, parent, lo, hi, String(child), 0));
    return;
  }
  if (!("tag" in child)) {
    for (const node of child)
      mountTree(node, root, parent, tables);
    return;
  }
  const { tag, props, children } = child;
  const [lo, hi] = keyPair(scope, props.key);
  switch (tag) {
    case "VirtualList": {
      const id = props.templateId ?? props.id;
      const action = tables.templates.get(id);
      if (action && props.onAction)
        scope.registerAction(action, props.onAction);
      else if (action)
        scope.borrowed.push(action);
      const list = handle(host.nb_rt_mount_vlist(root, parent, lo, hi, id, props.viewportHeight ?? props.rowHeight));
      if (props.source !== undefined)
        valueBinding(scope, props.source, (value) => {
          if (typeof value === "number" || typeof value === "boolean") {
            check(host.nb_rt_vlist_set_synthetic_count(list, typeof value === "number" ? value : value ? 1e5 : 0));
          } else {
            check(host.nb_rt_vlist_set_rows_json(list, JSON.stringify(value)));
          }
        });
      if (props.selected !== undefined)
        valueBinding(scope, props.selected, (key) => check(host.nb_rt_vlist_set_selected(list, key)));
      return;
    }
    case "Field": {
      const field = handle(host.nb_rt_bind_field(root, parent, fieldForm(scope, props).handle, props.pointer, widgetCodes[props.widget ?? "text"]));
      if (props.styleId !== undefined)
        check(host.nb_rt_set_style(field, props.styleId));
      return;
    }
    case "SecretField": {
      const field = handle(host.nb_rt_bind_secret_field(root, parent, fieldForm(scope, props).handle, props.pointer));
      if (props.styleId !== undefined)
        check(host.nb_rt_set_style(field, props.styleId));
      return;
    }
    case "Keymap": {
      const table = tables.keymaps.get(props.__nbKeymap ?? "");
      if (!table)
        throw new HostFailure(-3);
      handle(host.nb_rt_bind_keymap(root, parent, table.index));
      const onAction = props.onAction;
      if (onAction)
        for (const name of table.actions)
          scope.registerAction(name, onAction);
      else
        scope.borrowed.push(...table.actions);
      return;
    }
    case "FocusScope": {
      let node;
      const style = mountValue(scope, props.styleId ?? 0, (value) => check(host.nb_rt_set_style(node, value)));
      node = handle(host.nb_rt_create_box(root, parent, lo, hi, style));
      for (const nested of children)
        mountTree(nested, root, node, tables);
      const on = (flag) => flag !== undefined && read(flag);
      valueBinding(scope, () => (on(props.trap) ? 1 : 0) | (on(props.restoreFocus) ? 2 : 0) | (on(props.autoFocus) ? 4 : 0) | (props.roving === "horizontal" ? 8 : 0), (flags) => check(host.nb_rt_bind_focus_scope(root, node, flags)));
      return;
    }
    case "Text":
    case "Button":
    case "Show":
    case "Box": {
      let node;
      const style = mountValue(scope, props.styleId ?? 0, (value) => check(host.nb_rt_set_style(node, value)));
      if (tag === "Button") {
        if (props.onAction)
          scope.registerAction(props.action, props.onAction);
        else
          scope.borrowed.push(props.action);
      }
      if (tag === "Text" || tag === "Button") {
        const fallback = textChildren(children.length ? children : props.children);
        const text = props.text ?? props.label ?? fallback;
        const source = typeof text === "function" ? () => String(text()) : String(text);
        const initial = mountValue(scope, source, (value) => check(host.nb_rt_set_text(node, value)));
        node = handle(host.nb_rt_create_text(root, parent, lo, hi, initial, style));
        if (tag === "Button")
          handle(host.nb_rt_register_action(root, node, props.action));
      } else {
        node = handle(host.nb_rt_create_box(root, parent, lo, hi, style));
        for (const nested of children)
          mountTree(nested, root, node, tables);
        if (tag === "Show")
          show(scope, host, node, props.when, props.form);
      }
      return;
    }
    default:
      throw new HostFailure(-3);
  }
}
function clearScope(scope, host) {
  for (const effect of scope.effects)
    detach(effect);
  scope.actions.clear();
  scope.effects.clear();
  scope.dirty.clear();
  scope.statusEffects.clear();
  scope.borrowed.length = 0;
  scope.namedForms.clear();
  let result = 0;
  for (const form of scope.forms) {
    try {
      const status = host.nb_rt_close_form(form.handle);
      if (status !== -1)
        check(status);
    } catch (error) {
      result ||= code(error);
    }
  }
  scope.forms.clear();
  return result;
}
function createApp(component, manifestJson, hash) {
  const manifest = JSON.parse(manifestJson);
  const templates = new Map(manifest.templates.map((template) => [template.id, template.on_click_action]));
  const keymaps = new Map((manifest.keymaps ?? []).map((keymap, index) => [keymap.id, { index, actions: [...new Set(keymap.bindings.map((binding) => binding.action))] }]));
  const tables = { templates, keymaps };
  const scopes = new Map;
  const actionScopes = new Map;
  let host;
  function run(scope, nextPhase, apply) {
    if (!host)
      return -1;
    if (phase)
      return -6;
    phase = nextPhase;
    activeScope = scope;
    activeHost = host;
    try {
      apply();
      return 0;
    } catch (error) {
      return code(error);
    } finally {
      activeScope = undefined;
      activeHost = undefined;
      phase = undefined;
    }
  }
  function dispose(root) {
    if (phase)
      return -6;
    const scope = scopes.get(root);
    if (!scope || !host)
      return 0;
    scopes.delete(root);
    for (const name of scope.actions.keys())
      actionScopes.delete(name);
    return clearScope(scope, host);
  }
  return {
    load(nextHost, contractMetaJson) {
      if (phase)
        return -6;
      if (host || !component || !nextHost)
        return -3;
      try {
        const meta = JSON.parse(contractMetaJson);
        if (meta.abi_version !== 1 || meta.contract_version !== manifest.contract_version || !["macos", "web", "headless"].includes(meta.platform) || typeof meta.contract_sha256 !== "string" || hash && meta.contract_sha256 && hash !== meta.contract_sha256)
          return -5;
        const loaded = meta.keymaps ?? [];
        const ids = [...keymaps.keys()];
        if (!Array.isArray(loaded) || loaded.length !== ids.length || loaded.some((id, i) => id !== ids[i]))
          return -5;
      } catch {
        return -5;
      }
      host = nextHost;
      return 0;
    },
    mount(root, parent) {
      const setup = component;
      if (!host || !setup)
        return -1;
      if (phase)
        return -6;
      if (scopes.has(root) || root <= 0 || parent <= 0)
        return -3;
      const scope = {
        actions: new Map,
        forms: new Set,
        namedForms: new Map,
        effects: new Set,
        dirty: new Set,
        statusEffects: new Set,
        borrowed: [],
        nextKey: 0,
        registerAction(name, action) {
          if (actionScopes.has(name))
            throw new HostFailure(-3);
          const previous = scope.actions.get(name);
          if (previous && previous !== action)
            throw new HostFailure(-3);
          scope.actions.set(name, action);
        }
      };
      const result = run(scope, "mount", () => {
        mountTree(setup(), root, parent, tables);
        for (const name of scope.borrowed) {
          if (scope.actions.has(name))
            continue;
          if (!shorthands.has(name))
            throw new HostFailure(-3);
          scope.registerAction(name, shorthand(name));
        }
        for (const update of scope.statusEffects)
          update();
      });
      if (result === 0) {
        scopes.set(root, scope);
        for (const name of scope.actions.keys())
          actionScopes.set(name, scope);
      } else
        clearScope(scope, host);
      return result;
    },
    dispatch(actionName, payload, generation) {
      if (phase)
        return -6;
      const scope = actionScopes.get(actionName);
      const action = scope?.actions.get(actionName);
      return scope && action ? run(scope, "action", () => action(actionName, payload, generation)) : -1;
    },
    flush() {
      if (phase)
        return -6;
      for (const scope of scopes.values()) {
        const result = run(scope, "flush", () => {
          const drainDirty = () => {
            let pass = 0;
            while (scope.dirty.size > 0) {
              if (++pass > 64)
                throw new Error("flush cascade exceeded 64 passes");
              for (const effect of [...scope.dirty]) {
                scope.dirty.delete(effect);
                try {
                  effect.run();
                } catch (error) {
                  scope.dirty.add(effect);
                  throw error;
                }
              }
            }
          };
          drainDirty();
          for (const update of scope.statusEffects)
            update();
          drainDirty();
        });
        if (result)
          return result;
      }
      return 0;
    },
    drain(_budgetMs) {
      return phase ? -6 : 0;
    },
    dispose,
    close() {
      if (phase)
        return -6;
      let result = 0;
      for (const root of scopes.keys()) {
        const status = dispose(root);
        result ||= status;
      }
      host = undefined;
      component = undefined;
      templates.clear();
      keymaps.clear();
      return result;
    }
  };
}

// nbtsx-src:TaskDeskSlice.tsx
function TaskDeskSlice() {
  const [stress, setStress] = createSignal(false);
  const [listFocus, setListFocus] = createSignal(0);
  const [detailFocus, setDetailFocus] = createSignal(0);
  const [paletteOpen, setPaletteOpen] = createSignal(false);
  const [receiptsOpen, setReceiptsOpen] = createSignal(false);
  const [command, setCommand] = createSignal(0);
  const edit = openForm("tasks_update", "", {});
  const palette = openForm("command_palette", "", {});
  const create = openForm("tasks_create", "", {});
  const search = openForm("task_search", "", {});
  openForm("tasks_delete", "", {});
  const handledByHost = () => {};
  const commands = ["Save Task", "Focus task list", "Focus task details"];
  const focusList = () => setListFocus(listFocus() + 1);
  const focusDetail = () => setDetailFocus(detailFocus() + 1);
  const save = () => submitForm(edit);
  return [
    jsx("Keymap", { __nbKeymap: "km_188db2d9" }),
    jsx("Box", { ["styleId"]: 30 }, jsx("Box", { ["styleId"]: 29 }, jsx("Button", { ["action"]: "refresh_tasks", ["styleId"]: 22, ["label"]: "Refresh", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "new_task", ["styleId"]: 22, ["label"]: "+ New Task", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "copy_mcp", ["styleId"]: 39, ["label"]: "Copy STDIO MCP Cmd", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "toggle_theme", ["styleId"]: 38, ["label"]: "Dark", ["onAction"]: handledByHost })), jsx("Box", { ["layout"]: "row-split", ["styleId"]: 20 }, jsx("FocusScope", { ["layout"]: "list-pane", ["styleId"]: 21, ["autoFocus"]: () => listFocus() % 2 === 1 }, jsx("Keymap", { ["onAction"]: focusDetail, __nbKeymap: "km_cfc8a4a8" }), jsx("FocusScope", { ["autoFocus"]: () => listFocus() > 0 && listFocus() % 2 === 0 }, jsx("Button", { ["action"]: "toggle_stress", ["styleId"]: 22, ["label"]: () => stress() ? "Live tasks" : "100k stress", ["onAction"]: () => setStress(!stress()) })), jsx("Text", { ["styleId"]: 51, ["text"]: "Search title or ID" }), jsx("Field", { ["form"]: search, ["pointer"]: "/query", ["styleId"]: 40 }), jsx("Box", { ["styleId"]: 36 }, jsx("Button", { ["action"]: "filter_all", ["styleId"]: 45, ["label"]: "All", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "filter_open", ["styleId"]: 46, ["label"]: "Open", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "filter_in_progress", ["styleId"]: 47, ["label"]: "In Progress", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "filter_blocked", ["styleId"]: 48, ["label"]: "Blocked", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "filter_done", ["styleId"]: 49, ["label"]: "Done", ["onAction"]: handledByHost })), jsx("VirtualList", { ["id"]: "task_list", ["templateId"]: "task_row", ["rowHeight"]: 44, ["styleId"]: 1, ["selectedStyleId"]: 2, ["source"]: stress, ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "open_palette", ["styleId"]: 22, ["label"]: "Commands", ["onAction"]: () => {
      setCommand(0);
      setPaletteOpen(true);
    } })), jsx("FocusScope", { ["layout"]: "detail-pane", ["styleId"]: 23, ["autoFocus"]: () => detailFocus() % 2 === 1 }, jsx("Keymap", { ["onAction"]: focusList, __nbKeymap: "km_8eb4f9bb" }), jsx("Box", { ["styleId"]: 31 }, jsx("Text", { ["styleId"]: 24, ["text"]: "Select a task" }), jsx("Text", { ["styleId"]: 52, ["text"]: "" }), jsx("Text", { ["styleId"]: 25, ["text"]: "Title" }), jsx("FocusScope", { ["autoFocus"]: () => detailFocus() > 0 && detailFocus() % 2 === 0 }, jsx("Field", { ["form"]: edit, ["styleId"]: 40, ["pointer"]: "/title", ["widget"]: "text" })), jsx("Show", { ["styleId"]: 70, ["when"]: false }, jsx("Text", { ["styleId"]: 70, ["text"]: "Use 3 to 120 characters." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Status" }), jsx("Field", { ["form"]: edit, ["styleId"]: 40, ["pointer"]: "/status", ["widget"]: "enum" }), jsx("Show", { ["styleId"]: 71, ["when"]: false }, jsx("Text", { ["styleId"]: 71, ["text"]: "Choose a valid status." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Priority" }), jsx("Field", { ["form"]: edit, ["styleId"]: 40, ["pointer"]: "/priority", ["widget"]: "stepper" }), jsx("Show", { ["styleId"]: 72, ["when"]: false }, jsx("Text", { ["styleId"]: 72, ["text"]: "Choose a priority from 1 to 5." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Needs review" }), jsx("Field", { ["form"]: edit, ["styleId"]: 40, ["pointer"]: "/needs_review", ["widget"]: "checkbox" }), jsx("Show", { ["styleId"]: 73, ["when"]: false }, jsx("Text", { ["styleId"]: 73, ["text"]: "Clear Needs review before marking this task Done." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Audit note" }), jsx("SecretField", { ["form"]: edit, ["styleId"]: 40, ["pointer"]: "/audit_note" }), jsx("Show", { ["styleId"]: 74, ["when"]: false }, jsx("Text", { ["styleId"]: 74, ["text"]: "Use 1 to 500 characters for the audit note." })), jsx("Button", { ["action"]: "submit_edit", ["styleId"]: 43, ["label"]: "Save Task", ["onAction"]: save }), jsx("Box", { ["styleId"]: 34 }, jsx("Button", { ["action"]: "ask_delete", ["styleId"]: 42, ["label"]: "Delete Task", ["onAction"]: handledByHost })), jsx("Box", { ["styleId"]: 33 }, jsx("Button", { ["action"]: "confirm_delete", ["styleId"]: 22, ["label"]: "Confirm Delete", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "cancel_delete", ["styleId"]: 22, ["label"]: "Cancel", ["onAction"]: handledByHost })), jsx("Text", { ["styleId"]: 53, ["text"]: "Task removed. Copy your edits before discarding." }), jsx("Button", { ["action"]: "discard_draft", ["styleId"]: 54, ["label"]: "Discard Draft", ["onAction"]: handledByHost }), jsx("Text", { ["styleId"]: 55, ["text"]: "The server task changed." }), jsx("Box", { ["styleId"]: 66 }, jsx("Button", { ["action"]: "conflict_reload", ["styleId"]: 62, ["label"]: "Reload Server", ["onAction"]: () => resolveConflict(edit, "reload") }), jsx("Button", { ["action"]: "conflict_keep", ["styleId"]: 63, ["label"]: "Rebase & Keep Mine", ["onAction"]: () => resolveConflict(edit, "rebase_keep") }), jsx("Button", { ["action"]: "retry_conflict", ["styleId"]: 56, ["label"]: "Retry Refresh", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "cancel_conflict", ["styleId"]: 57, ["label"]: "Cancel Conflict", ["onAction"]: handledByHost }))), jsx("Box", { ["styleId"]: 32 }, jsx("Text", { ["styleId"]: 25, ["text"]: "New Task (POST /tasks)" }), jsx("Text", { ["styleId"]: 25, ["text"]: "Title (3–120 characters)" }), jsx("Field", { ["form"]: create, ["pointer"]: "/title", ["widget"]: "text", ["styleId"]: 40 }), jsx("Show", { ["styleId"]: 75, ["when"]: false }, jsx("Text", { ["styleId"]: 75, ["text"]: "Use 3 to 120 characters." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Initial status" }), jsx("Field", { ["form"]: create, ["pointer"]: "/status", ["widget"]: "enum", ["styleId"]: 40 }), jsx("Show", { ["styleId"]: 76, ["when"]: false }, jsx("Text", { ["styleId"]: 76, ["text"]: "Choose a valid status." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Priority (1 highest, 5 lowest)" }), jsx("Field", { ["form"]: create, ["pointer"]: "/priority", ["widget"]: "stepper", ["styleId"]: 40 }), jsx("Show", { ["styleId"]: 77, ["when"]: false }, jsx("Text", { ["styleId"]: 77, ["text"]: "Choose a priority from 1 to 5." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Needs human review" }), jsx("Field", { ["form"]: create, ["pointer"]: "/needs_review", ["widget"]: "checkbox", ["styleId"]: 40 }), jsx("Show", { ["styleId"]: 78, ["when"]: false }, jsx("Text", { ["styleId"]: 78, ["text"]: "Clear Needs review before marking this task Done." })), jsx("Text", { ["styleId"]: 25, ["text"]: "Audit note (write-only)" }), jsx("SecretField", { ["form"]: create, ["pointer"]: "/audit_note", ["styleId"]: 40 }), jsx("Show", { ["styleId"]: 79, ["when"]: false }, jsx("Text", { ["styleId"]: 79, ["text"]: "Use 1 to 500 characters for the audit note." })), jsx("Button", { ["action"]: "submit_create", ["styleId"]: 44, ["label"]: "Create Task (POST)", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "back_to_edit", ["styleId"]: 22, ["label"]: "Back to Edit", ["onAction"]: handledByHost })), jsx("Box", { ["styleId"]: 64 }, jsx("Text", { ["styleId"]: 65, ["text"]: "Write outcome unknown." }), jsx("Button", { ["action"]: "replay_frozen", ["styleId"]: 61, ["label"]: "Replay Same Key", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "reconcile_frozen", ["styleId"]: 22, ["label"]: "Reconcile Read", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "mark_reconciled", ["styleId"]: 22, ["label"]: "Mark Reconciled", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "abandon_frozen", ["styleId"]: 22, ["label"]: "Abandon", ["onAction"]: handledByHost })), jsx("Button", { ["action"]: "toggle_receipts", ["styleId"]: 22, ["label"]: "Receipts", ["onAction"]: () => setReceiptsOpen(!receiptsOpen()) }), jsx("Show", { ["when"]: receiptsOpen }, jsx("Text", { ["styleId"]: 58, ["text"]: "No receipts yet" }), jsx("Box", { ["styleId"]: 36 }, jsx("Button", { ["action"]: "receipt_older", ["styleId"]: 22, ["label"]: "Older Receipt", ["onAction"]: handledByHost }), jsx("Button", { ["action"]: "receipt_newer", ["styleId"]: 22, ["label"]: "Newer Receipt", ["onAction"]: handledByHost })))), jsx("Show", { ["when"]: paletteOpen }, jsx("FocusScope", { ["layout"]: "command-palette", ["styleId"]: 28, ["trap"]: true, ["autoFocus"]: true, ["restoreFocus"]: true }, jsx("Keymap", { ["onAction"]: (action) => {
      if (action === "previous_command" || action === "next_command") {
        const step = action === "next_command" ? 1 : commands.length - 1;
        setCommand((command() + step) % commands.length);
        return;
      }
      setPaletteOpen(false);
      if (action === "run_palette") {
        if (command() === 0)
          save();
        else if (command() === 1)
          focusList();
        else
          focusDetail();
      }
    }, __nbKeymap: "km_3abc416e" }), jsx("Text", { ["text"]: "Command palette" }), jsx("Text", { ["styleId"]: 25, ["text"]: "Command input" }), jsx("Field", { ["form"]: palette, ["pointer"]: "/query", ["styleId"]: 40 }), jsx("Text", { ["styleId"]: 25, ["text"]: "Tab to commands, then ↑ or ↓ to select" }), jsx("Button", { ["action"]: "run_palette", ["styleId"]: 22, ["label"]: () => "Run " + commands[command()] }), jsx("FocusScope", {}, jsx("Keymap", { __nbKeymap: "km_ca18ef9e" }), jsx("Button", { ["action"]: "close_palette", ["styleId"]: 22, ["label"]: "Close" }))))), jsx("Text", { ["styleId"]: 37, ["text"]: "" }))
  ];
}

// nbtsx:nbtsx:entry
var lifecycle = createApp(TaskDeskSlice, globalThis.__nbRowTemplatesJson, "e120eb5f97b6f0c3c983e2d2573e7c3b37aad381e773c4f88164d9566bd28211");
if (typeof TaskDeskSlice !== "function")
  throw new TypeError("nb-tsx entry must export a component function");
globalThis.__nbApp = lifecycle;
var nbtsx_entry_default = lifecycle;
export {
  nbtsx_entry_default as default
};
