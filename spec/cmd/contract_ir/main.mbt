// Print TaskDesk's `Contract IR` on stdout and nothing else, so
// `webbit-tsgen` is fed from the live registry rather than a saved snapshot:
//
//   moon run --target native spec/cmd/contract_ir \
//     | bun run <webbit>/tools/webbit-tsgen/cli.ts - -o <out>/taskdesk.contract.ts

///|
const EXPECTED_OPS : Int32 = 5

///|
fn main {
  let ir = @wb.render_contract_ir(
    @api.contract_app(),
    @api.contract_discovery_config(),
    principal=@api.contract_principal(),
    deps=@wb.RuntimeDeps::new(
      idempotency=@wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
        as &@wb.IdempotencyStore,
    ),
  )
  // A principal missing a scope drops operations from discovery without any
  // error, so a short IR must fail the pipeline instead of generating a
  // silently smaller client.
  let count = match ir {
    Object(fields) =>
      match fields.get("operations") {
        Some(Array(ops)) => ops.length()
        _ => 0
      }
    _ => 0
  }
  if count != EXPECTED_OPS {
    eprintln(
      "contract_ir: expected \{EXPECTED_OPS} operations, rendered \{count}",
    )
    @env.exit(1)
  }
  println(ir.stringify(indent=2))
}
