///|
test "the reconnect ladder is 500ms, 1s, 2s then 5s forever" {
  assert_eq(sse_backoff_ms(0), 500UL)
  assert_eq(sse_backoff_ms(1), 1_000UL)
  assert_eq(sse_backoff_ms(2), 2_000UL)
  assert_eq(sse_backoff_ms(3), 5_000UL)
  assert_eq(sse_backoff_ms(9), 5_000UL)
}

///|
test "only 401 and 403 stop the reconnect ladder" {
  assert_true(sse_is_auth_revoked("HTTP 401"))
  assert_true(sse_is_auth_revoked("HTTP 403"))
  // Everything SseClient can otherwise report is a transport hiccup. Treating
  // any of these as terminal would leave the window silently stale.
  for
    reason in [
      "EOF", "Idle timeout", "Unexpected Content-Type", "HTTP 500", "HTTP 503", "Could not start stream.",
      "Invalid URL", "Recv failure: Connection reset by peer",
    ] {
    assert_false(sse_is_auth_revoked(reason))
  }
}

///|
test "sse_event_seq reads the watermark off changed and resync frames" {
  assert_eq(
    sse_event_seq(
      "{\"seq\":42,\"kind\":\"updated\",\"task_id\":\"tsk_a\",\"revision\":3,\"actor\":\"agent-stdio\"}",
    ),
    Some("42"),
  )
  assert_eq(
    sse_event_seq("{\"seq\":7,\"reason\":\"too_far_behind\"}"),
    Some("7"),
  )
  // A keep-alive comment, a truncated frame or an unavailable frame carries no
  // watermark, and must not be mistaken for seq 0.
  assert_eq(sse_event_seq(""), None)
  assert_eq(sse_event_seq("{\"code\":\"task.storage_unavailable\"}"), None)
  assert_eq(sse_event_seq("{\"seq\":"), None)
}

///|
test "sse_change_summary names the actor behind a remote write" {
  assert_eq(
    sse_change_summary(
      "{\"seq\":9,\"kind\":\"updated\",\"task_id\":\"tsk_a\",\"revision\":4,\"actor\":\"agent-stdio\",\"created_at\":1}",
    ),
    "updated tsk_a -> r4 by agent-stdio",
  )
  assert_eq(sse_change_summary("not json"), "remote change")
}

///|
test "a fresh link reports Connecting and still wants to be ticked" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  assert_eq(link.badge(), "Connecting")
  assert_true(link.wants_tick())
  link.last_seq = "17"
  link.phase = Live
  assert_eq(link.badge(), "Live #17")
  link.phase = Waiting(0UL)
  assert_eq(link.badge(), "Reconnecting")
  link.phase = Revoked
  assert_eq(link.badge(), "Auth Revoked")
  // A revoked link is terminal, so the window may sleep again.
  assert_false(link.wants_tick())
  link.dispose()
}

///|
test "a revoked link never reconnects, whatever the client reports" {
  // No server is listening on port 1, so the real client closes on its own; the
  // link must stay revoked and must not walk the backoff ladder.
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  link.phase = Revoked
  for round in 0..<4 {
    let out = link.tick(round.to_uint64() * 1_000UL)
    assert_false(out.refresh_list)
    assert_true(link.phase is Revoked)
  }
  assert_eq(link.attempt, 0)
  link.dispose()
}

///|
test "a refused connection schedules the first rung of the ladder" {
  // Nothing listens on port 1. The refusal comes from libcurl on its own
  // thread, so this waits on real time for the close rather than assuming the
  // first tick already sees it.
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  let deadline = now_ms() + 15_000UL
  let mut scheduled : UInt64? = None
  while now_ms() < deadline && scheduled is None {
    let now = now_ms()
    ignore(link.tick(now))
    if link.phase is Waiting(due) {
      scheduled = Some(due - now)
    }
  }
  link.dispose()
  assert_eq(scheduled, Some(sse_backoff_ms(0)))
  assert_eq(link.attempt, 1)
}

///|
test "a reconnect fires exactly when it falls due" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  link.phase = Waiting(1_000UL)
  ignore(link.tick(999UL))
  assert_true(link.phase is Waiting(_))
  ignore(link.tick(1_000UL))
  // Reopened, which is what keeps a window that slept through an outage from
  // staying silently stale.
  assert_true(link.phase is Connecting)
  link.dispose()
}

///|
test "changed advances the displayed watermark and asks for a list refresh" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  link.last_seq = "41"
  link.resume_id = Some("43")
  let out = SseOutcome::new()
  let data =
    #|{"seq":42,"kind":"updated","task_id":"tsk_a","revision":3,"actor":"agent-stdio"}
  link.absorb(Some("changed"), data, out)
  assert_eq(link.last_seq, "42")
  assert_eq(link.resume_id, Some("43"))
  assert_true(out.refresh_list)
  assert_false(out.full_reload)
  assert_true(out.redraw)
  assert_eq(out.last_change, "updated tsk_a -> r3 by agent-stdio")
}

///|
test "resync overrides the transport cursor with the restart point from data" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  link.resume_id = Some("41")
  let out = SseOutcome::new()
  link.absorb(Some("resync"), "{\"seq\":50}", out)
  assert_eq(link.last_seq, "50")
  assert_eq(link.resume_id, Some("50"))
  assert_false(link.distrust_cursor)
  assert_true(out.full_reload)
  assert_true(out.refresh_list)
  assert_true(out.redraw)
}

///|
test "resync without a watermark marks the resume cursor untrustworthy" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  link.resume_id = Some("41")
  let out = SseOutcome::new()
  link.absorb(Some("resync"), "{}", out)
  assert_true(link.distrust_cursor)
  assert_true(out.full_reload)
  assert_true(out.refresh_list)
}

///|
test "unavailable keeps the watermark and cursor and only requests a redraw" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  link.last_seq = "41"
  link.resume_id = Some("41")
  let out = SseOutcome::new()
  link.absorb(
    Some("unavailable"),
    "{\"code\":\"task.storage_unavailable\"}",
    out,
  )
  assert_eq(link.last_seq, "41")
  assert_eq(link.resume_id, Some("41"))
  assert_false(link.distrust_cursor)
  assert_false(out.refresh_list)
  assert_false(out.full_reload)
  assert_true(out.redraw)
  assert_true(link.note.contains("unavailable"))
}

///|
test "the stream URL never doubles its separator on a trailing slash" {
  // `//events` is a 404, and a 404 is not an auth refusal, so the link would
  // have climbed the backoff ladder forever while the badge said "Reconnecting".
  for
    origin in [
      "http://127.0.0.1:8787", "http://127.0.0.1:8787/", "http://127.0.0.1:8787///",
    ] {
    let link = SseLink::new(origin, "human-alice")
    defer link.dispose()
    assert_eq(link.url, "http://127.0.0.1:8787/events")
  }
}

///|
test "the client's cursor is adopted once, not re-applied every tick" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  // The client's `last_event_id()` persists between ticks. Re-assigning it
  // every tick overwrote the restart point a `resync` had supplied in its
  // `data` on the tick before, silently resuming from a cursor the server had
  // already told us was unusable.
  assert_true(link.adopt_cursor(Some("12")))
  assert_eq(link.resume_id, Some("12"))
  // Same value, next tick: not news, so nothing moves.
  assert_false(link.adopt_cursor(Some("12")))
  let out = SseOutcome::new()
  link.absorb(Some("resync"), "{\"seq\":50}", out)
  assert_eq(link.resume_id, Some("50"))
  // The stale client id is still "12" on the following tick and must not win.
  assert_false(link.adopt_cursor(Some("12")))
  assert_eq(link.resume_id, Some("50"))
  // A genuinely new id does.
  assert_true(link.adopt_cursor(Some("51")))
  assert_eq(link.resume_id, Some("51"))
}

///|
test "an empty event id clears the cursor instead of being ignored" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  link.resume_id = Some("12")
  link.observed_event_id = Some("12")
  // An empty `id:` is the server explicitly clearing the cursor, which is not
  // the same as having no opinion about it.
  assert_false(link.adopt_cursor(Some("")))
  assert_eq(link.resume_id, None)
}

///|
test "connect forgets the observed id so its own clear is not read as news" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  ignore(link.adopt_cursor(Some("12")))
  link.open()
  // `connect` clears the client's id. Had `open` not forgotten what it last
  // saw, the next tick would read `None` as a change and wipe the resume point
  // the reconnect is carrying.
  assert_eq(link.observed_event_id, None)
  assert_eq(link.resume_id, Some("12"))
  assert_false(link.adopt_cursor(None))
  assert_eq(link.resume_id, Some("12"))
}

///|
test "a gap stops costing a full reload once the stream hands out a new id" {
  let link = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer link.dispose()
  link.phase = Live
  link.distrust_cursor = true
  // The reload the gap forced has happened; this id is a restart point taken
  // after it, so the gap is no longer a reason to throw the cursor away. Without
  // this the session paid a full reload on every later reconnect.
  assert_true(link.adopt_cursor(Some("77")))
  assert_false(link.distrust_cursor)
  assert_eq(link.resume_id, Some("77"))

  // While the stream is *not* live the gap still stands: a reconnect has to
  // start clean, because the id was handed out before the reload.
  let reconnecting = SseLink::new("http://127.0.0.1:1", "human-alice")
  defer reconnecting.dispose()
  reconnecting.phase = Waiting(0UL)
  reconnecting.distrust_cursor = true
  assert_true(reconnecting.adopt_cursor(Some("77")))
  assert_true(reconnecting.distrust_cursor)
}
