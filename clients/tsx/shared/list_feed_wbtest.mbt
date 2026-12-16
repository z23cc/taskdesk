///|
test "task list converts CJK titles and boolean review flags to row JSON" {
  let first = task_fixture()
  let second = {
    ..first,
    id: "tsk_second",
    title: "待审查",
    status: "blocked",
    priority: 3,
    needs_review: true,
    revision: 4,
  }
  let list : Json = {
    "items": Json::array([task_json(first), task_json(second)]),
  }
  let tasks = parse_task_list(list)
  assert_eq(tasks, [first, second])
  let serialized = rows_json(tasks)
  guard @transport.parse_body(serialized) is Parsed(Array(rows)) else {
    fail("expected row JSON array")
  }
  let expected : Array[Json] = [
    {
      "id": "tsk_first",
      "title": "任务 initial",
      "status": "open",
      "priority": 2,
      "needs_review": false,
    },
    {
      "id": "tsk_second",
      "title": "待审查",
      "status": "blocked",
      "priority": 3,
      "needs_review": true,
    },
  ]
  assert_eq(rows, expected)
}

///|
test "requests during a list load coalesce into exactly one follow-up" {
  let feed = TaskListFeed::new(credentials=@transport.Credentials::none())
  let wire = ScriptedTransport::new()
  let first = task_fixture()
  let second = { ..first, title: "刷新 after change", revision: 2, }
  feed.request()
  assert_false(feed.pump(wire, 0UL))
  assert_true(feed.active())
  assert_eq(wire.requests.length(), 1)
  assert_eq(wire.requests[0].1.path, "/tasks")
  feed.request()
  feed.request()
  assert_false(feed.pump(wire, 1UL))
  assert_eq(wire.requests.length(), 1)

  let first_list : Json = { "items": [task_json(first)] }
  wire.reply(@transport.FakeReply::ok(first_list))
  assert_true(feed.pump(wire, 2UL))
  assert_eq(feed.loads(), 1)
  assert_eq(feed.rows(), [first])
  assert_true(feed.active())
  let second_list : Json = { "items": [task_json(second)] }
  wire.reply(@transport.FakeReply::ok(second_list))
  assert_true(feed.pump(wire, 3UL))
  assert_eq(feed.loads(), 2)
  assert_eq(feed.rows(), [second])
  assert_false(feed.active())
  assert_false(feed.pump(wire, 4UL))
  assert_eq(wire.requests.length(), 2)
}

///|
test "list feed backs off after an error and clears the error on retry success" {
  let feed = TaskListFeed::new(credentials=@transport.Credentials::none())
  let wire = ScriptedTransport::new()
  feed.request()
  wire.completion = Some(Err(NotSent(reason="list temporarily unavailable")))
  assert_false(feed.pump(wire, 100UL))
  assert_eq(feed.last_error(), "list temporarily unavailable")
  assert_eq(feed.loads(), 0)
  assert_true(feed.active())

  let row = task_fixture()
  let list : Json = { "items": [task_json(row)] }
  wire.reply(@transport.FakeReply::ok(list))
  feed.request()
  assert_false(feed.pump(wire, 349UL))
  assert_eq(wire.requests.length(), 1)
  assert_true(feed.pump(wire, 350UL))
  assert_eq(wire.requests.length(), 2)
  assert_eq(feed.loads(), 1)
  assert_eq(feed.rows(), [row])
  assert_eq(feed.last_error(), "")
  assert_false(feed.active())
}
