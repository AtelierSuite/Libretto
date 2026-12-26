import assert from "node:assert/strict";

const docListeners = new Map();
let activeSelection = null;
let activeExec = null;
globalThis.Node = { ELEMENT_NODE: 1, TEXT_NODE: 3 };
globalThis.window = { addEventListener() {} };
globalThis.CSS = { escape: (value) => value };
globalThis.document = {
  createElement: () => ({ getContext: () => ({ measureText: () => ({ width: 10 }) }) }),
  fonts: { add() {} },
  addEventListener(type, fn) {
    if (!docListeners.has(type)) docListeners.set(type, []);
    docListeners.get(type).push(fn);
  },
  getSelection: () => activeSelection,
  execCommand: (...args) => activeExec?.(...args),
};
const { PageEditor } = await import("../../app/pages.js");
const { DocumentWindow } = await import("../../app/window.js");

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

// Helper: minimal in-memory DOM, Selection and engine for behaviour tests of sync/redraw/queueing.
function makeDomHarness(initialLines, engineHandler) {
  let paragraphs = [];
  let nextId = 1;
  const flowListeners = new Map();
  const messages = [];

  const makeParagraph = (id, text) => {
    const p = {
      nodeType: 1,
      nodeName: "P",
      tagName: "P",
      dataset: id ? { id } : {},
      classList: { contains: () => false },
      getAttribute: () => null,
      parentNode: null,
      parentElement: null,
      closest: (sel) => (sel.includes("p") ? p : null),
      contains: (node) => node === p || node === textNode,
      children: [],
      childNodes: [],
      get lastChild() { return this.childNodes.at(-1) ?? null; },
      get textContent() { return textNode.data; },
    };
    const textNode = {
      nodeType: 3,
      data: text,
      parentNode: p,
      parentElement: p,
    };
    p.childNodes = [textNode];
    p.textNode = textNode;
    return p;
  };

  const flow = {
    isConnected: false,
    contentEditable: "true",
    get children() { return paragraphs; },
    querySelector(sel) {
      const m = sel.match(/\[data-id="([^"]+)"\]/);
      if (m) return paragraphs.find((p) => p.dataset.id === m[1]) ?? null;
      return paragraphs[0] ?? null;
    },
    querySelectorAll(sel) {
      const m = sel.match(/\[data-id="([^"]+)"\]/);
      if (m) return paragraphs.filter((p) => p.dataset.id === m[1]);
      return [...paragraphs];
    },
    contains(node) {
      return Boolean(node && (node === flow || paragraphs.some((p) => p === node || p.textNode === node)));
    },
    addEventListener(type, fn) { flowListeners.set(type, fn); },
  };

  const setLines = (blocks) => {
    paragraphs = blocks.map((b) => {
      const p = makeParagraph(b.id, b.text);
      p.parentNode = flow;
      p.parentElement = flow;
      return p;
    });
  };

  let selState = { aNode: null, aOff: 0, fNode: null, fOff: 0 };
  const selectionObj = {
    get rangeCount() { return selState.aNode ? 1 : 0; },
    get anchorNode() { return selState.aNode; },
    get anchorOffset() { return selState.aOff; },
    get focusNode() { return selState.fNode; },
    get focusOffset() { return selState.fOff; },
    get isCollapsed() { return selState.aNode === selState.fNode && selState.aOff === selState.fOff; },
    setBaseAndExtent(aNode, aOff, fNode, fOff) {
      selState = { aNode, aOff, fNode, fOff };
    },
    selectAllChildren() {
      if (!paragraphs.length) return;
      const first = paragraphs[0].textNode;
      const last = paragraphs.at(-1).textNode;
      selState = { aNode: first, aOff: 0, fNode: last, fOff: last.data.length };
    },
    modify(alter, direction, granularity) {
      if (!selState.fNode) return;
      let pIdx = paragraphs.findIndex((p) => p === selState.fNode || p.textNode === selState.fNode);
      if (pIdx < 0) return;
      let off = selState.fOff;
      const moveOnly = alter === "move";
      if (moveOnly && !this.isCollapsed && (direction === "left" || direction === "right")) {
        const aIdx = paragraphs.findIndex((p) => p === selState.aNode || p.textNode === selState.aNode);
        const forward = aIdx < pIdx || (aIdx === pIdx && selState.aOff <= off);
        if (direction === "left") {
          pIdx = forward ? aIdx : pIdx;
          off = forward ? selState.aOff : off;
        } else {
          pIdx = forward ? pIdx : aIdx;
          off = forward ? off : selState.aOff;
        }
      } else if (granularity === "character") {
        if (direction === "left" || direction === "backward") {
          if (off > 0) off -= 1;
          else if (pIdx > 0) { pIdx -= 1; off = paragraphs[pIdx].textNode.data.length; }
        } else {
          if (off < paragraphs[pIdx].textNode.data.length) off += 1;
          else if (pIdx + 1 < paragraphs.length) { pIdx += 1; off = 0; }
        }
      } else if (granularity === "lineboundary") {
        off = (direction === "left" || direction === "backward") ? 0 : paragraphs[pIdx].textNode.data.length;
      } else if (granularity === "line") {
        if (direction === "backward" && pIdx > 0) { pIdx -= 1; off = Math.min(off, paragraphs[pIdx].textNode.data.length); }
        if (direction === "forward" && pIdx + 1 < paragraphs.length) { pIdx += 1; off = Math.min(off, paragraphs[pIdx].textNode.data.length); }
      }
      const target = paragraphs[pIdx].textNode;
      if (moveOnly) selState = { aNode: target, aOff: off, fNode: target, fOff: off };
      else selState = { ...selState, fNode: target, fOff: off };
    },
  };

  const editor = Object.create(PageEditor.prototype);
  const engine = {
    info: { allowsTyping: true },
    failure: null,
    call: (cmd, args) => engineHandler(cmd, args, editor),
  };
  Object.assign(editor, {
    engine,
    doc: { drawing: 1 },
    dirty: new Set(),
    structureChanged: false,
    composing: false,
    redrawPending: false,
    redrawing: null,
    syncTimer: null,
    syncing: Promise.resolve(),
    newStep: false,
    pendingEdits: 0,
    renderToken: 0,
    locked: 0,
    commandDepth: 0,
    queuedInputs: [],
    flow,
    host: { addEventListener() {} },
    paginate() {},
    dispatchEvent(event) {
      if (event.type === "message") messages.push(event.detail);
    },
    render(doc) {
      this.redrawPending = false;
      this.doc = doc;
      this.dirty.clear();
      this.structureChanged = false;
      setLines(doc.blocks);
    },
  });
  editor.bindInput();
  setLines(initialLines.map((text) => ({ id: `p${nextId++}`, text })));

  const activate = () => {
    activeSelection = selectionObj;
    activeExec = (cmd, _ui, arg) => {
      if (flow.contentEditable === "false") return;
      if (!selState.aNode) return;
      const aIdx = paragraphs.findIndex((p) => p === selState.aNode || p.textNode === selState.aNode);
      const fIdx = paragraphs.findIndex((p) => p === selState.fNode || p.textNode === selState.fNode);
      if (aIdx < 0 || fIdx < 0) return;
      const startFirst = aIdx < fIdx || (aIdx === fIdx && selState.aOff <= selState.fOff);
      const sIdx = startFirst ? aIdx : fIdx;
      const sOff = startFirst ? selState.aOff : selState.fOff;
      const eIdx = startFirst ? fIdx : aIdx;
      const eOff = startFirst ? selState.fOff : selState.aOff;
      const collapsed = sIdx === eIdx && sOff === eOff;
      const collapseTo = (idx, off) => {
        const node = paragraphs[idx].textNode;
        selState = { aNode: node, aOff: off, fNode: node, fOff: off };
      };
      const deleteRange = () => {
        if (collapsed) return;
        const head = paragraphs[sIdx].textNode.data.slice(0, sOff);
        const tail = paragraphs[eIdx].textNode.data.slice(eOff);
        paragraphs[sIdx].textNode.data = head + tail;
        editor.dirty.add(paragraphs[sIdx]);
        if (eIdx > sIdx) {
          paragraphs.splice(sIdx + 1, eIdx - sIdx);
          editor.structureChanged = true;
        }
        collapseTo(sIdx, sOff);
      };
      if (cmd === "insertText") {
        deleteRange();
        const p = paragraphs[sIdx];
        p.textNode.data = p.textNode.data.slice(0, sOff) + arg + p.textNode.data.slice(sOff);
        editor.dirty.add(p);
        collapseTo(sIdx, sOff + arg.length);
      } else if (cmd === "insertParagraph") {
        deleteRange();
        const p = paragraphs[sIdx];
        const before = p.textNode.data.slice(0, sOff);
        const after = p.textNode.data.slice(sOff);
        p.textNode.data = before;
        const created = makeParagraph(null, after);
        created.parentNode = flow;
        created.parentElement = flow;
        paragraphs.splice(sIdx + 1, 0, created);
        editor.dirty.add(p);
        editor.dirty.add(created);
        editor.structureChanged = true;
        collapseTo(sIdx + 1, 0);
      } else if (cmd === "delete") {
        if (!collapsed) {
          deleteRange();
        } else if (sOff > 0) {
          const p = paragraphs[sIdx];
          p.textNode.data = p.textNode.data.slice(0, sOff - 1) + p.textNode.data.slice(sOff);
          editor.dirty.add(p);
          collapseTo(sIdx, sOff - 1);
        } else if (sIdx > 0) {
          const prev = paragraphs[sIdx - 1];
          const joinOff = prev.textNode.data.length;
          prev.textNode.data += paragraphs[sIdx].textNode.data;
          paragraphs.splice(sIdx, 1);
          editor.dirty.add(prev);
          editor.structureChanged = true;
          collapseTo(sIdx - 1, joinOff);
        }
      }
    };
  };
  activate();

  const setCaret = (pIdx, offset) => {
    activate();
    const node = paragraphs[pIdx].textNode;
    selState = { aNode: node, aOff: offset, fNode: node, fOff: offset };
  };

  const clickAt = (pIdx, offset) => {
    setCaret(pIdx, offset);
    flowListeners.get("mouseup")?.();
  };

  const typeChar = (ch) => {
    activate();
    let prevented = false;
    editor.beforeInput({
      inputType: "insertText",
      data: ch,
      isComposing: false,
      cancelable: true,
      preventDefault() { prevented = true; },
    });
    if (!prevented) activeExec("insertText", false, ch);
  };

  const pressEnter = () => {
    activate();
    let prevented = false;
    editor.beforeInput({
      inputType: "insertParagraph",
      isComposing: false,
      cancelable: true,
      preventDefault() { prevented = true; },
    });
    if (!prevented) activeExec("insertParagraph", false);
  };

  const pressBackspace = () => {
    activate();
    let prevented = false;
    editor.beforeInput({
      inputType: "deleteContentBackward",
      isComposing: false,
      cancelable: true,
      preventDefault() { prevented = true; },
    });
    if (!prevented) activeExec("delete", false);
  };

  const pressArrow = (key, { shift = false } = {}) => {
    activate();
    let prevented = false;
    editor.keyDown({
      key,
      shiftKey: shift,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      isComposing: false,
      keyCode: 0,
      preventDefault() { prevented = true; },
    });
    if (!prevented) {
      const dir = key === "ArrowLeft" ? "left" : key === "ArrowRight" ? "right" : key === "ArrowUp" ? "backward" : "forward";
      const gran = (key === "ArrowUp" || key === "ArrowDown") ? "line" : "character";
      selectionObj.modify(shift ? "extend" : "move", dir, gran);
    }
  };

  const flushEdits = () => {
    activate();
    return DocumentWindow.prototype.flushEdits.call({
      document: { id: "doc" },
      isPreview: false,
      isText: false,
      engine,
      pages: editor,
    });
  };

  return {
    editor,
    engine,
    flowListeners,
    messages,
    activate,
    setCaret,
    clickAt,
    typeChar,
    pressEnter,
    pressBackspace,
    pressArrow,
    flushEdits,
    lines: () => paragraphs.map((p) => p.textContent),
  };
}

const raceTimeout = (promise, ms = 200) => Promise.race([
  promise.then(() => "ok"),
  new Promise((resolve) => setTimeout(() => resolve("TIMEOUT"), ms)),
]);

// 8. P1: Calling sync() / flushEdits() during a redraw with queued typing must not deadlock, and must send the queued edit.
{
  let resolveRender;
  let editBlocks = null;
  const h = makeDomHarness(["hello"], (cmd, args) => {
    if (cmd === "render") return new Promise((resolve) => { resolveRender = resolve; });
    if (cmd === "edit") {
      editBlocks = args.blocks.map((b) => (b.r ? b.r.map((r) => r.t ?? "").join("") : b.id));
      return Promise.resolve({ labels: {} });
    }
    return Promise.resolve({});
  });
  h.setCaret(0, 5);

  const drawing = h.editor.refresh();
  h.typeChar("k");
  const synced = h.editor.sync();
  const flushed = h.flushEdits();

  resolveRender({ drawing: 2, runStyles: [], blocks: [{ id: "p1", text: "hello" }] });
  await drawing;
  assert.equal(await raceTimeout(synced), "ok", "sync() must not deadlock when queued typing replays during a redraw");
  assert.equal(await raceTimeout(flushed), "ok", "flushEdits() must finish without hanging");
  assert.deepEqual(h.lines(), ["hellok"]);
  assert.deepEqual(editBlocks, ["hellok"]);
  assert.equal(h.editor.dirty.size, 0);
}

// 9. P2: Arrow keys pressed while typing is held during a redraw stay in order with queued letters.
{
  let resolveRender;
  const h = makeDomHarness(["("], (cmd) => {
    if (cmd === "render") return new Promise((resolve) => { resolveRender = resolve; });
    return Promise.resolve({ labels: {} });
  });
  h.setCaret(0, 1);

  const drawing = h.editor.refresh();
  h.typeChar(")");
  h.pressArrow("ArrowLeft");
  h.typeChar("x");

  resolveRender({ drawing: 2, runStyles: [], blocks: [{ id: "p1", text: "(" }] });
  await drawing;
  assert.deepEqual(h.lines(), ["(x)"]);
}

// 10. P2: Clicking another paragraph while typing is held keeps earlier letters in the first paragraph and later letters in the clicked paragraph.
{
  let resolveRender;
  const h = makeDomHarness(["one", "two"], (cmd) => {
    if (cmd === "render") return new Promise((resolve) => { resolveRender = resolve; });
    return Promise.resolve({ labels: {} });
  });
  h.setCaret(0, 3);

  const drawing = h.editor.refresh();
  h.typeChar("A");
  h.typeChar("B");
  h.clickAt(1, 3);
  h.typeChar("C");

  resolveRender({ drawing: 2, runStyles: [], blocks: [{ id: "p1", text: "one" }, { id: "p2", text: "two" }] });
  await drawing;
  assert.deepEqual(h.lines(), ["oneAB", "twoC"]);
}

// 11. P2: Queued typing is still replayed and sent by flushEdits() after locking for close or open.
{
  let resolveRender;
  let savedText = null;
  const h = makeDomHarness(["old"], (cmd, args) => {
    if (cmd === "render") return new Promise((resolve) => { resolveRender = resolve; });
    if (cmd === "edit") {
      savedText = args.blocks.map((b) => (b.r ? b.r.map((r) => r.t ?? "").join("") : b.id));
      return Promise.resolve({ labels: {} });
    }
    return Promise.resolve({});
  });
  h.setCaret(0, 3);

  const drawing = h.editor.refresh();
  h.typeChar("Z");
  h.editor.lock();
  const flushed = h.flushEdits();

  resolveRender({ drawing: 2, runStyles: [], blocks: [{ id: "p1", text: "old" }] });
  await drawing;
  assert.equal(await raceTimeout(flushed), "ok", "flushEdits() while locked must finish");
  assert.deepEqual(savedText, ["oldZ"]);
  assert.equal(h.editor.queuedInputs.length, 0);
  h.editor.unlock();
}

// 12. Follow-up: Committing Japanese IME text during a command that does not redraw must not insert it twice.
{
  const h = makeDomHarness(["hello"], async () => ({ labels: {} }));
  h.setCaret(0, 5);
  h.flowListeners.get("compositionstart")();
  h.editor.beginCommand();
  // Browser puts committed text into the DOM before compositionend.
  h.editor.flow.children[0].textNode.data = "hello日本";
  h.setCaret(0, 7);
  h.flowListeners.get("compositionend")({ data: "日本" });
  h.editor.endCommand();

  assert.deepEqual(h.lines(), ["hello日本"]);
  assert.ok(h.editor.dirty.size > 0 || h.editor.structureChanged, "committed composition must be marked dirty to sync");
}

// 13. Engine failure during a pending redraw ends flushEdits() with an error and clears redrawPending instead of hanging.
{
  let rejectRender;
  const h = makeDomHarness(["hello"], (cmd) => {
    if (cmd === "render") return new Promise((_, reject) => { rejectRender = reject; });
    return Promise.resolve({});
  });
  h.setCaret(0, 5);

  const drawing = h.editor.refresh().catch(() => {});
  const flushed = h.flushEdits();
  const crash = new Error("engine crashed");
  h.engine.failure = crash;
  rejectRender(crash);
  await drawing;
  await assert.rejects(flushed, /engine crashed/);
  assert.equal(h.editor.redrawPending, false);
}

// 14. Fast deterministic randomized test: mixes letters, Return, Backspace, arrows, clicks, Undo, Redo and Save
// with async redraws and compares fast vs slow final text across 40 fixed seeds.
{
  const makeRng = (seed) => {
    let s = seed >>> 0;
    return () => { s = (Math.imul(1664525, s) + 1013904223) >>> 0; return s / 4294967296; };
  };

  const runSeed = async (seed, fast) => {
    const rng = makeRng(seed);
    const delayRng = makeRng(seed ^ 0x9e3779b9);
    let docBlocks = [
      { id: "p1", text: "alpha" },
      { id: "p2", text: "beta" },
      { id: "p3", text: "gamma" },
    ];
    let nextBlockId = 4;
    let drawingNum = 1;
    const undoStack = [];
    const redoStack = [];
    const clone = (blocks) => blocks.map((b) => ({ ...b }));
    const tick = (n) => new Promise((resolve) => setTimeout(resolve, n));

    let coalescing = false;
    const h = makeDomHarness(docBlocks.map((b) => b.text), async (cmd, args) => {
      if (fast) await tick(1 + Math.floor(delayRng() * 3));
      if (cmd === "edit") {
        if (!coalescing) {
          undoStack.push(clone(docBlocks));
          coalescing = true;
        }
        redoStack.length = 0;
        const byId = new Map(docBlocks.map((b) => [b.id, b]));
        docBlocks = args.blocks.map((b) => {
          if (b.id && !b.r && byId.has(b.id)) return { ...byId.get(b.id) };
          const text = (b.r ?? []).map((r) => r.t ?? "").join("");
          return { id: b.id && byId.has(b.id) ? b.id : `p${nextBlockId++}`, text };
        });
        return { labels: {} };
      }
      if (cmd === "render") {
        return { drawing: ++drawingNum, runStyles: [], blocks: clone(docBlocks) };
      }
      if (cmd === "undo" && undoStack.length) {
        coalescing = false;
        redoStack.push(clone(docBlocks));
        docBlocks = undoStack.pop();
        h.editor.refresh();
        return {};
      }
      if (cmd === "redo" && redoStack.length) {
        coalescing = false;
        undoStack.push(clone(docBlocks));
        docBlocks = redoStack.pop();
        h.editor.refresh();
        return {};
      }
      return {};
    });
    h.setCaret(0, 5);

    const letters = "ab()xy";
    const steps = 12;
    for (let step = 0; step < steps; step++) {
      const r = rng();
      if (r < 0.35) {
        h.typeChar(letters[Math.floor(rng() * letters.length)]);
      } else if (r < 0.45) {
        h.pressEnter();
      } else if (r < 0.55) {
        h.pressBackspace();
      } else if (r < 0.72) {
        h.pressArrow(["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"][Math.floor(rng() * 4)]);
      } else if (r < 0.82) {
        const idx = Math.floor(rng() * Math.min(3, h.lines().length));
        h.clickAt(idx, h.lines()[idx].length);
      } else if (r < 0.90) {
        await h.flushEdits();
        h.editor.beginCommand();
        await h.engine.call("undo");
        h.editor.endCommand();
      } else if (r < 0.95) {
        await h.flushEdits();
        h.editor.beginCommand();
        await h.engine.call("redo");
        h.editor.endCommand();
      } else {
        h.flushEdits();
      }
      if (!fast) await h.flushEdits();
      else if (delayRng() < 0.35) h.editor.sync();
    }
    assert.equal(await raceTimeout(h.flushEdits(), 500), "ok", `seed ${seed} (fast=${fast}) hung`);
    return { dom: h.lines(), eng: docBlocks.map((b) => b.text) };
  };

  for (let seed = 1; seed <= 40; seed++) {
    const fast = await runSeed(seed, true);
    const slow = await runSeed(seed, false);
    assert.deepEqual(fast.dom, fast.eng, `seed ${seed}: DOM diverged from engine`);
    assert.deepEqual(fast.eng, slow.eng, `seed ${seed}: fast diverged from slow`);
  }
}

// 15. An idle page stays idle: syncing with nothing changed schedules no further sync or layout.
{
  let scheduled = 0;
  let paginated = 0;
  const editor = makeEditor(async () => ({ labels: {} }));
  const records = [];
  editor.observer = { takeRecords: () => records.splice(0) };
  editor.scheduleSync = () => { scheduled++; };
  editor.paginate = () => { paginated++; };
  await editor.sync();
  assert.equal(scheduled, 0);
  assert.equal(paginated, 0);

  editor.flow.nodeType = Node.ELEMENT_NODE;
  records.push({ target: editor.flow, type: "childList", addedNodes: [], removedNodes: [] });
  editor.noteMutations(editor.observer.takeRecords());
  assert.equal(scheduled, 1);
  assert.equal(paginated, 1);
}
