import { test } from "node:test";
import assert from "node:assert/strict";

import { formatLogEvent } from "./log.mjs";

test("Postgres updates keep cleared columns, whitespace and JSON array positions", () => {
  const payload = {
    eventType: "UPDATE",
    old: { id: 42, assignee_id: 7, note: "  Call back  " },
    new: {
      id: 42,
      assignee_id: null,
      note: "",
      labels: [],
      metadata: {},
      positions: ["start", null, "", " ", [], {}, "end"],
    },
  };

  const row = formatLogEvent("postgres", "UPDATE", structuredClone(payload));
  assert.deepEqual(row.payload, payload);
});

test("Postgres rows still redact credentials and limit long strings and nesting", () => {
  const row = formatLogEvent("postgres", "INSERT", {
    new: {
      url: "https://example.com/?apikey=secret",
      note: "x".repeat(513),
      levels: [[[[["too deep"]]]]],
    },
  });

  assert.deepEqual(row.payload.new, {
    url: "https://example.com/?apikey=[redacted]",
    note: `${"x".repeat(512)}… (513 chars)`,
    levels: [[[[["[nested]"]]]]],
  });
});

test("client logs still unwrap data and compact empty values", () => {
  const row = formatLogEvent("channel", "phx_reply", {
    data: { status: " ok ", reason: null, errors: [], items: [null, "", {}, false, 0] },
  });

  assert.deepEqual(row.payload, { status: "ok", items: [false, 0] });
});
