// Negative half of the pointer boundary: this file MUST fail with exactly one
// TS2322, on the marked line. `scripts/gen_contract_ts.sh` asserts that.

import type { ReadablePointer, WriteOnlyPointer } from "../taskdesk.contract.ts";

declare const secret: WriteOnlyPointer<"tasks_update">;

export const leaked: ReadablePointer<"tasks_update"> = secret; // EXPECT TS2322
