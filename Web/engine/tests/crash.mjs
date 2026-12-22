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
  await assert.rejects(request, { fatal: true, message: "trap" });
}
assert.equal(alerts, 1);
assert.equal(client.worker.posts, 2);
assert.equal(client.pending.size, 0);
assert.ok(client.worker.stopped);
