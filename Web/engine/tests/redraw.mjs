import assert from "node:assert/strict";

globalThis.window = {};
globalThis.CSS = { escape: (value) => value };
globalThis.document = {
  createElement: () => ({ getContext: () => ({ measureText: () => ({ width: 10 }) }) }),
  fonts: { add() {} },
};
const { PageEditor } = await import("../../app/pages.js");

function makeEditor(call) {
  const editor = Object.create(PageEditor.prototype);
  Object.assign(editor, {
    engine: { call, info: {} },
    doc: { drawing: 1 },
    dirty: new Set(),
    structureChanged: false,
    composing: false,
    redrawPending: false,
    syncTimer: null,
    syncing: Promise.resolve(),
    newStep: false,
    pendingEdits: 0,
    renderToken: 0,
    flow: { children: [], querySelectorAll: () => [] },
    rendered: [],
    selection: () => null,
    select() {},
    paginate() {},
    read: () => [{ k: "p", id: "p1", r: [{ t: "AB" }] }],
    relabel: () => false,
    dispatchEvent() {},
    render(doc) {
      this.redrawPending = false;
      this.doc = doc;
      this.dirty.clear();
      this.structureChanged = false;
      this.rendered.push(doc);
    },
  });
  return editor;
}

// 1. Typing while refresh() is awaiting render must not be overwritten, and must redraw after sync().
{
  let resolveRender;
  let version = 1;
  const calls = [];
  const editor = makeEditor((cmd, args) => {
    calls.push(cmd);
    if (cmd === "render" && version === 1) return new Promise((resolve) => { resolveRender = resolve; });
    if (cmd === "edit") {
      version = 2;
      return Promise.resolve({ labels: {} });
    }
    return Promise.resolve({ drawing: version, runStyles: [], text: "AB" });
  });
  const p = { dataset: { id: "p1" }, classList: { contains: () => false } };
  editor.flow.children = [p];

  const drawing = editor.refresh();
  editor.dirty.add(p);
  resolveRender({ drawing: 1, runStyles: [], text: "A" });
  await drawing;

  assert.equal(editor.rendered.length, 0);
  assert.equal(editor.dirty.size, 1);
  assert.equal(editor.redrawPending, true);

  await editor.sync();
  assert.equal(editor.rendered.length, 1);
  assert.equal(editor.rendered[0].text, "AB");
  assert.equal(editor.redrawPending, false);
}

// 2. Composing with an IME defers refresh() until composition finishes.
{
  let renderCalls = 0;
  const editor = makeEditor(async (cmd) => {
    if (cmd === "render") renderCalls++;
    return { drawing: 2, runStyles: [], text: "composed" };
  });
  editor.composing = true;
  await editor.refresh();
  assert.equal(renderCalls, 0);
  assert.equal(editor.rendered.length, 0);
  assert.equal(editor.redrawPending, true);

  editor.composing = false;
  await editor.sync();
  assert.equal(renderCalls, 1);
  assert.equal(editor.rendered.length, 1);
  assert.equal(editor.redrawPending, false);
}

// 3. A stale render finishing while sync() has an edit in flight must not overwrite the page.
{
  let resolveStaleRender;
  let resolveEdit;
  let renderCount = 0;
  const editor = makeEditor((cmd) => {
    if (cmd === "render") {
      renderCount++;
      if (renderCount === 1) return new Promise((resolve) => { resolveStaleRender = resolve; });
      return Promise.resolve({ drawing: 3, runStyles: [], text: "after-edit" });
    }
    if (cmd === "edit") return new Promise((resolve) => { resolveEdit = resolve; });
    return Promise.resolve({});
  });
  const p = { dataset: { id: "p1" }, classList: { contains: () => false } };
  editor.flow.children = [p];

  const stale = editor.refresh();
  editor.dirty.add(p);
  const synced = editor.sync();
  resolveStaleRender({ drawing: 2, runStyles: [], text: "stale" });
  await stale;
  assert.equal(editor.rendered.length, 0);

  resolveEdit({ labels: {} });
  await synced;
  assert.equal(editor.rendered.length, 1);
  assert.equal(editor.rendered[0].text, "after-edit");
}

// 4. Opening a new document (keepSelection: false) renders immediately.
{
  const editor = makeEditor(async () => ({ drawing: 1, runStyles: [], text: "new" }));
  await editor.refresh({ keepSelection: false });
  assert.equal(editor.rendered.length, 1);
  assert.equal(editor.rendered[0].text, "new");
}

// 5. Typing while a command redraw is in flight is queued and replayed on the new drawing, not applied to the stale DOM.
{
  let resolveRender;
  const replayed = [];
  const editor = makeEditor((cmd) => {
    if (cmd === "render") return new Promise((resolve) => { resolveRender = resolve; });
    return Promise.resolve({ labels: {} });
  });
  editor.insertText = (text, style) => { replayed.push({ text, style, drawing: editor.doc.drawing }); };

  editor.beginCommand();
  const drawing = editor.refresh();
  editor.endCommand();
  assert.equal(editor.redrawPending, true);

  let prevented = false;
  editor.beforeInput({
    inputType: "insertText",
    data: "z",
    isComposing: false,
    cancelable: true,
    preventDefault() { prevented = true; },
  });
  assert.equal(prevented, true);
  assert.equal(editor.dirty.size, 0);
  assert.equal(replayed.length, 0);

  resolveRender({ drawing: 2, runStyles: [], text: "bolded" });
  await drawing;
  assert.equal(editor.rendered.length, 1);
  assert.equal(editor.rendered[0].text, "bolded");
  assert.deepEqual(replayed, [{ text: "z", style: null, drawing: 2 }]);
}

// 6. A command that does not trigger a redraw still flushes queued inputs once it finishes.
{
  const replayed = [];
  const editor = makeEditor(async () => ({}));
  editor.insertText = (text) => { replayed.push(text); };

  editor.beginCommand();
  let prevented = false;
  editor.beforeInput({
    inputType: "insertText",
    data: "!",
    isComposing: false,
    cancelable: true,
    preventDefault() { prevented = true; },
  });
  assert.equal(prevented, true);
  assert.equal(replayed.length, 0);

  editor.endCommand();
  assert.deepEqual(replayed, ["!"]);
}

// 7. Japanese IME composition in progress during a pending redraw does not send preedit edits,
// renders the command result on compositionend, and replays the committed text at the saved selection.
{
  let renderCalls = 0;
  let editCalls = 0;
  const listeners = new Map();
  const selected = [];
  const replayed = [];
  const editor = makeEditor(async (cmd) => {
    if (cmd === "render") {
      renderCalls++;
      return { drawing: 2, runStyles: [], text: "undone" };
    }
    if (cmd === "edit") {
      editCalls++;
      return { labels: {} };
    }
    return {};
  });
  editor.flow = {
    children: [],
    querySelector: () => null,
    querySelectorAll: () => [],
    addEventListener(type, fn) { listeners.set(type, fn); },
    contains: () => true,
  };
  editor.host = { addEventListener() {} };
  editor.selection = () => ({ anchor: { p: "p1", o: 3 }, focus: { p: "p1", o: 3 } });
  editor.select = (anchor, focus) => { selected.push({ anchor, focus }); };
  editor.insertText = (text) => { replayed.push({ text, drawing: editor.doc.drawing }); };
  editor.bindInput();

  listeners.get("compositionstart")();
  assert.equal(editor.composing, true);
  editor.dirty.add({ dataset: { id: "p1" } });
  await editor.sync();
  assert.equal(editCalls, 0);

  await editor.refresh();
  assert.equal(renderCalls, 0);
  assert.equal(editor.redrawPending, true);

  listeners.get("compositionend")({ data: "日本" });
  await editor.redrawing;
  assert.equal(renderCalls, 1);
  assert.equal(editCalls, 0);
  assert.equal(editor.rendered.length, 1);
  assert.equal(editor.rendered[0].text, "undone");
  assert.deepEqual(replayed, [{ text: "日本", drawing: 2 }]);
  assert.deepEqual(selected.at(-1), { anchor: { p: "p1", o: 3 }, focus: { p: "p1", o: 3 } });
}
