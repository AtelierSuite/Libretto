import assert from "node:assert/strict";

globalThis.window = { showSaveFilePicker: async () => ({
  queryPermission: async () => "prompt", requestPermission: async () => "denied",
}) };
const { writeHandle, saveFileAs } = await import("../../app/files.js");
let aborted = false;
const handle = { createWritable: async () => ({
  write: async () => { throw new Error("Disk full"); },
  abort: async () => { aborted = true; },
}) };
const bytes = new Uint8Array([0, 128, 255]);
await assert.rejects(writeHandle(handle, bytes), /Disk full/);
assert.equal(aborted, true);
assert.equal(await saveFileAs(bytes, "Draft.docx", { mime: "application/test", extension: "docx" }), null);

const blobs = new Map();
globalThis.indexedDB = {
  open() {
    const request = { result: {
      transaction() {
        const tx = { objectStore: () => ({
          put(value, id) {
            assert.ok(value instanceof Uint8Array);
            blobs.set(id, value);
            return { result: id };
          },
          get: id => ({ result: blobs.get(id) }),
        }) };
        queueMicrotask(() => tx.oncomplete());
        return tx;
      },
    } };
    queueMicrotask(() => request.onsuccess());
    return request;
  },
};
const { writeDraft, readDraft } = await import("../../app/storage.js");
assert.equal(await writeDraft("draft", bytes), "database");
assert.deepEqual(await readDraft("draft", "database"), bytes);
blobs.set("old", new Blob([bytes]));
assert.deepEqual(await readDraft("old"), bytes);

// A write that failed partway leaves an empty file, with the draft in IndexedDB.
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { storage: { getDirectory: async () => ({
  getDirectoryHandle: async () => ({
    getFileHandle: async () => ({
      getFile: async () => new Blob([]),
      createWritable: async () => { throw new Error("Not supported"); },
    }),
  }),
}) } } });
assert.equal(await writeDraft("fallback", bytes), "database");
assert.deepEqual(await readDraft("fallback"), bytes);
