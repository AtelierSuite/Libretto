import assert from "node:assert/strict";
import { EngineClient } from "../../app/engine-client.js";

globalThis.Worker = class extends EventTarget {
  posts = 0;
  postMessage() { this.posts++; }
  terminate() { this.stopped = true; }
};

const client = new EngineClient();
let alerts = 0;
client.addEventListener("fatal", () => alerts++);
const pending = [client.call("open"), client.call("info")];
client.receive({ id: 1, fatal: true, error: "trap" });
client.worker.dispatchEvent(new Event("error"));
for (const request of [...pending, client.call("save")]) {
  await assert.rejects(request, { message: "trap" });
}
assert.equal(alerts, 1);
assert.equal(client.worker.posts, 2);
assert.equal(client.pending.size, 0);
assert.ok(client.worker.stopped);

// A failed open must not dispatch content or document events for the old session.
{
  const client = new EngineClient();
  let contentEvents = 0;
  let documentEvents = 0;
  client.addEventListener("content", () => contentEvents++);
  client.addEventListener("document", () => documentEvents++);
  const request = client.call("open", { name: "Bad.docx" });
  client.receive({ id: 1, response: { ok: false, error: "Bad file", state: { version: 3, edited: true } } });
  await assert.rejects(request, { message: "Bad file" });
  assert.equal(contentEvents, 0);
  assert.equal(documentEvents, 0);
  assert.equal(client.state.version, 3);
}

// Mutating commands emit commandstart before the request and commandend after content events.
{
  const client = new EngineClient();
  const events = [];
  client.state = { version: 1, edited: false };
  client.info = {};
  client.addEventListener("commandstart", (e) => events.push(`start:${e.detail.cmd}`));
  client.addEventListener("content", (e) => events.push(`content:${e.detail.cmd}`));
  client.addEventListener("commandend", (e) => events.push(`end:${e.detail.cmd}`));
  const request = client.call("format", { set: { b: true } });
  assert.deepEqual(events, ["start:format"]);
  client.receive({ id: 1, response: { ok: true, state: { version: 2, edited: true } } });
  await request;
  assert.deepEqual(events, ["start:format", "content:format", "end:format"]);
}
