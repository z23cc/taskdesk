// Positive half of the generated contract's pointer boundary. Must type-check
// with zero errors; its negative twin lives in `negative/`.

import type {
  ReadablePointer,
  ReconcileOp,
  RevisionPointer,
  WriteOnlyPointer,
} from "./taskdesk.contract.ts";

type Equal<A, B> =
  (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B ? 1 : 2 ? true : false;

function expectTrue<T extends true>(value: T): T {
  return value;
}

// Every editable non-secret field of the update form is readable.
const readable: readonly ReadablePointer<"tasks_update">[] = [
  "/title",
  "/status",
  "/priority",
  "/needs_review",
];

export const checks = [
  readable,
  expectTrue<Equal<WriteOnlyPointer<"tasks_update">, "/audit_note">>(true),
  expectTrue<Equal<RevisionPointer<"tasks_update">, "/expected_revision">>(true),
  expectTrue<Equal<RevisionPointer<"tasks_delete">, "/expected_revision">>(true),
  expectTrue<Equal<ReconcileOp<"tasks_update">, "tasks_get" | "tasks_list">>(true),
  expectTrue<Equal<Extract<ReadablePointer<"tasks_update">, "/audit_note">, never>>(true),
] as const;
