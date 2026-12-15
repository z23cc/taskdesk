///|
test "conflict_diff lists only changed editable fields as pointer, local and remote" {
  let baseline = parse_task_item(sample_item_json()).unwrap()
  let draft = @ob.DraftState::new(
    form_instance_id=1UL,
    contract=task_update_contract(),
    base_revision="1",
    values=summary_fields(baseline),
  )
  let remote = parse_task_item(
    sample_item_json(title="Remote title", needs_review=false, revision=2),
  ).unwrap()
  assert_eq(conflict_diff(draft, server_snapshot_of(remote)), [
    "/title: Draft the plan -> Remote title", "/needs_review: true -> false",
  ])
}

///|
test "conflict_diff is empty when the editable values still match" {
  let baseline = parse_task_item(sample_item_json()).unwrap()
  let draft = @ob.DraftState::new(
    form_instance_id=1UL,
    contract=task_update_contract(),
    base_revision="1",
    values=summary_fields(baseline),
  )
  let remote = parse_task_item(
    sample_item_json(revision=2, updated_by="agent-stdio"),
  ).unwrap()
  assert_eq(conflict_diff(draft, server_snapshot_of(remote)), [])
}
