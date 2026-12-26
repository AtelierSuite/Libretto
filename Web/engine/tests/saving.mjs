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

const documents = new Map();
const blobs = new Map();
globalThis.indexedDB = {
  open() {
    const request = { result: {
      transaction(store) {
        const map = store === "documents" ? documents : blobs;
        const tx = { objectStore: () => ({
          put(value, id) {
            if (store === "blobs") assert.ok(value instanceof Uint8Array);
            const key = store === "documents" ? value.id : id;
            map.set(key, value);
            return { result: key };
          },
          get: id => ({ result: map.get(id) }),
          getAll: () => ({ result: [...map.values()] }),
          delete: id => { map.delete(id); return { result: undefined }; },
        }) };
        queueMicrotask(() => tx.oncomplete());
        return tx;
      },
    } };
    queueMicrotask(() => request.onsuccess());
    return request;
  },
};
const { writeDraft, readDraft, saveRecord } = await import("../../app/storage.js");
assert.equal(await writeDraft("draft", bytes), "database");
assert.deepEqual(await readDraft("draft", "database"), bytes);
blobs.set("old", new Blob([bytes]));
assert.deepEqual(await readDraft("old"), bytes);

// A write that failed partway leaves an empty file, with the draft in IndexedDB.
Object.defineProperty(globalThis, "navigator", { configurable: true, value: {
  platform: "",
  userAgent: "",
  storage: { getDirectory: async () => ({
    getDirectoryHandle: async () => ({
      getFileHandle: async () => ({
        getFile: async () => new Blob([]),
        createWritable: async () => { throw new Error("Not supported"); },
      }),
    }),
  }) },
} });
assert.equal(await writeDraft("fallback", bytes), "database");
assert.deepEqual(await readDraft("fallback"), bytes);

globalThis.window.addEventListener = () => {};
globalThis.document = { addEventListener() {} };
const { DocumentWindow } = await import("../../app/window.js");
function makeHandle(name, content) {
  const fileHandle = {
    name,
    queryPermission: async () => "granted",
    isSameEntry: async (other) => other === fileHandle,
    getFile: async () => new Blob([content]),
  };
  return fileHandle;
}

function makeWindow() {
  const opened = [];
  const win = Object.create(DocumentWindow.prototype);
  Object.assign(win, {
    document: null,
    drawing: Promise.resolve(),
    opened,
    flushEdits: async () => {},
    flushAutosave: async () => true,
    pages: { dispose() {} },
    engine: {
      info: { isText: true },
      call: async (cmd, args, payload) => {
        if (cmd === "open") opened.push({ args, payload });
      },
    },
    showDocument(record) {
      this.document = record;
      saveRecord({ ...record, openedAt: Date.now() });
    },
    showNotices() {},
    showMessage(message) { throw new Error(`unexpected message: ${message}`); },
  });
  return win;
}

// Stale Recent entry must reload fresh draft metadata by ID and open the draft.
{
  const handle = makeHandle("Notes.docx", new Uint8Array([9, 9]));
  const draftBytes = new Uint8Array([1, 2, 3]);
  await saveRecord({ id: "doc-1", name: "Notes.docx", openedAt: 10, draftAt: 20, draftStore: "database", draftName: "Notes.docx", handle });
  blobs.set("doc-1", draftBytes);
  const win = makeWindow();
  await win.openRecord({ id: "doc-1", name: "Notes.docx", openedAt: 10, handle });
  assert.equal(win.opened.length, 1);
  assert.equal(win.opened[0].args.draft, true);
  assert.deepEqual(win.opened[0].payload, draftBytes);
  assert.equal(documents.get("doc-1").draftAt, 20);
  assert.equal(documents.get("doc-1").draftStore, "database");
}

// When reading a draft fails, opening the file from disk must preserve the draft's metadata.
{
  const diskBytes = new Uint8Array([7, 8, 9]);
  const handle = makeHandle("Report.docx", diskBytes);
  await saveRecord({ id: "doc-2", name: "Report.docx", openedAt: 10, draftAt: 30, draftStore: "database", draftName: "Report.docx", handle });
  blobs.delete("doc-2");
  const win = makeWindow();
  await win.openRecord({ id: "doc-2", name: "Report.docx", openedAt: 10, handle });
  assert.equal(win.opened.length, 1);
  assert.equal(win.opened[0].args.draft, false);
  assert.deepEqual(win.opened[0].payload, diskBytes);
  assert.notEqual(win.document.id, "doc-2");
  assert.equal(documents.get("doc-2").draftAt, 30);
  assert.equal(documents.get("doc-2").draftStore, "database");
}

// Reopening the currently open document from a stale Recent entry flushes its draft first.
{
  const handle = makeHandle("Same.docx", new Uint8Array([4, 4]));
  const draftBytes = new Uint8Array([5, 6, 7]);
  const current = { id: "doc-3", name: "Same.docx", openedAt: 10, handle };
  await saveRecord({ ...current });
  const win = makeWindow();
  win.document = current;
  win.flushAutosave = async () => {
    blobs.set("doc-3", draftBytes);
    current.draftAt = 40;
    current.draftStore = "database";
    current.draftName = "Same.docx";
    await saveRecord({ ...current });
    return true;
  };
  await win.openRecord({ id: "doc-3", name: "Same.docx", openedAt: 10, handle });
  assert.equal(win.opened.length, 1);
  assert.equal(win.opened[0].args.draft, true);
  assert.deepEqual(win.opened[0].payload, draftBytes);
  assert.equal(documents.get("doc-3").draftAt, 40);
}

// Opening, creating, or opening a recent document locks editors from before flushEdits() until drawing finishes,
// and unlocks without disposing if opening fails.
{
  for (const mode of ["openFile", "openRecord", "newDocument", "openFails"]) {
    const events = [];
    let locked = 0;
    let disposed = 0;
    let messages = [];
    let finishDraw;
    const handle = makeHandle("Next.docx", new Uint8Array([1, 2]));
    await saveRecord({ id: "rec-lock", name: "Next.docx", openedAt: 1, handle });
    const win = Object.create(DocumentWindow.prototype);
    Object.assign(win, {
      document: { id: "old", name: "Old.docx", openedAt: 1 },
      drawing: Promise.resolve(),
      pages: {
        lock() { locked++; events.push("lock"); },
        unlock() { locked--; events.push("unlock"); },
        dispose() { disposed++; },
      },
      code: {
        lock() {},
        unlock() {},
        dispose() {},
      },
      flushEdits: async () => { events.push(`flushEdits:${locked}`); },
      flushAutosave: async () => { events.push(`flushAutosave:${locked}`); return true; },
      engine: {
        info: { isText: true },
        call: async (cmd) => {
          events.push(`${cmd}:${locked}`);
          if (mode === "openFails" && cmd === "open") throw new Error("Corrupt file");
          win.drawing = new Promise((resolve) => { finishDraw = resolve; });
        },
      },
      showDocument(record) { this.document = record; },
      showNotices() {},
      showMessage(message) { messages.push(message); },
    });
    const run = mode === "openFile" ? win.openFile({ name: "Next.docx", bytes: new Uint8Array([1]) })
      : mode === "openRecord" ? win.openRecord({ id: "rec-lock", name: "Next.docx", openedAt: 1, handle })
      : mode === "newDocument" ? win.newDocument()
      : win.openFile({ name: "Bad.docx", bytes: new Uint8Array([0]) });
    await new Promise((resolve) => setTimeout(resolve, 10));
    if (mode === "openFails") {
      await run;
      assert.equal(locked, 0);
      assert.equal(disposed, 0);
      assert.equal(win.document.id, "old");
      assert.equal(messages.length, 1);
      assert.equal(events[0], "lock");
      assert.equal(events[1], "flushEdits:1");
      assert.equal(events[2], "flushAutosave:1");
      assert.equal(events[3], "open:1");
      assert.equal(events[4], "unlock");
    } else {
      assert.ok(locked > 0, `${mode} must stay locked until drawing finishes`);
      finishDraw();
      await run;
      assert.equal(locked, 0, `${mode} must unlock after drawing finishes`);
      assert.equal(events[0], "lock");
      assert.ok(events.includes("flushEdits:1") || events.includes("flushEdits:2"));
    }
  }
}

// Reopening a file via Open while a newer draft record for the same file exists reuses the existing non-draft record
// instead of piling up duplicates, and never overwrites the draft record.
{
  const diskBytes = new Uint8Array([1, 2, 3]);
  const draftBytes = new Uint8Array([4, 5, 6]);
  const handle = makeHandle("Switch.docx", diskBytes);
  await saveRecord({ id: "switch-draft", name: "Switch.docx", openedAt: 100, draftAt: 100, draftStore: "database", draftName: "Switch.docx", handle });
  blobs.set("switch-draft", draftBytes);
  const win = makeWindow();
  const sameFile = () => [...documents.values()].filter((r) => r.handle === handle);

  await win.openFile({ name: "Switch.docx", bytes: diskBytes, handle });
  const cleanId = win.document.id;
  assert.notEqual(cleanId, "switch-draft");
  assert.equal(sameFile().length, 2);

  for (let i = 0; i < 4; i++) {
    await win.openRecord({ id: "switch-draft", name: "Switch.docx", openedAt: 100, handle });
    assert.equal(win.document.id, "switch-draft");
    assert.equal(documents.get("switch-draft").draftAt, 100);

    await win.openFile({ name: "Switch.docx", bytes: diskBytes, handle });
    assert.equal(win.document.id, cleanId);
    assert.equal(sameFile().length, 2);
    assert.equal(documents.get("switch-draft").draftAt, 100);
    assert.equal(documents.get(cleanId).draftAt, undefined);
  }
}
