import type { Operations as Generated } from "../../../spec/contract_ts/taskdesk.contract.ts";

declare module "@nativebit/tsx" {
  interface Operations extends Generated {
    readonly task_search: { readonly readablePointer: "/query" };
    readonly command_palette: { readonly readablePointer: "/query" };
  }
}
