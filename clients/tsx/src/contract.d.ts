import type { Operations as Generated } from "../../../spec/contract_ts/taskdesk.contract.ts";

declare module "@nativebit/tsx" {
  interface Operations extends Generated {
    readonly command_palette: { readonly readablePointer: "/query" };
  }
}
