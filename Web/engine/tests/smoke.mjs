import { automaticTicks } from "../../app/chart.js";
import { PageEditor } from "../../app/pages.js";
// Smoke tests for the WebAssembly engine, run with Node's built-ins only:
//
//   node Web/engine/tests/smoke.mjs [file.docx|file.md|file.pages|file.txt ...]
//
// Loads build/libretto-engine.wasm through the same engine.js the app uses,
// edits a document the way the page does, saves and reopens it in each
// format, and opens any files given.

import { readFile } from "node:fs/promises";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { basename } from "node:path";
import { strict as assert } from "node:assert";
import { Engine } from "../engine.js";

const web = new URL("../../", import.meta.url);
const engine = await Engine.load(readFile(fileURLToPath(new URL("build/libretto-engine.wasm", web))));
const strings = JSON.parse(await readFile(fileURLToPath(new URL("build/strings/app-en.json", web)), "utf8"));

let failures = 0;
function test(name, body) {
  try {
    body();
    console.log(`✔ ${name}`);
  } catch (error) {
    failures++;
    console.log(`✘ ${name}\n  ${error.stack}`);
  }
}

function call(cmd, args = {}, payload) {
  const { response, payload: output } = engine.call({ cmd, ...args }, payload);
  assert.ok(response.ok, `${cmd} failed: ${response.error}`);
  return { result: response.result, state: response.state, payload: output };
}

const render = () => call("render").result;
/** Each paragraph's text, as the page shows it. */
const texts = (doc = render()) => doc.blocks.filter((block) => block.k === "p")
  .map((block) => block.r.map((run) => run.t ?? (run.k === "tab" ? "\t" : "")).join(""));
/** A paragraph as the page sends it back after an edit: its runs, with their references. */
const typed = (block, text) => ({ k: "p", id: block.id, r: [{ r: block.r[0]?.r, t: text }] });

test("starts with the strings loaded", () => {
  call("init", { strings, locale: "en-US" });
  const { result } = call("new", { name: "Smoke.docx" });
  assert.equal(result.fileName, "Smoke.docx");
  assert.equal(result.isText, false);
  assert.equal(render().blocks.length, 1);
});

test("adds, edits and removes XML records in a repeating Word section", () => {
  const name = "MappedRows.docx";
  const { result } = call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  let fields = result.forms;
  function change(index, value, expected) {
    assert.equal(fields[index].locked, false);
    call("fillForm", { id: fields[index].id, value });
    fields = call("open", { name }, call("save", { keep: true }).payload).result.forms;
    assert.deepEqual(fields.filter(field => !field.id.startsWith("property/")).map(field => field.value), expected);
  }
  change(2, "Mia", ["2", "Ada", "Mia"]);
  change(0, "4", ["4", "Ada", "Mia", "", ""]);
  change(4, "小林", ["4", "Ada", "Mia", "", "小林"]);
  change(0, "1", ["1", "Ada"]);
  change(0, "2", ["2", "Ada", ""]);
  change(2, "Lin", ["2", "Ada", "Lin"]);
});

test("updates a nested text control bound to a custom XML attribute", () => {
  const name = "MappedName.docx";
  const { result } = call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [field, locked] = result.forms;
  assert.ok(!field.locked && locked.locked);
  call("fillForm", { id: field.id, value: "Zoë & 小林" });
  const reopened = call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(reopened.result.forms[0].value, "Zoë & 小林");
  assert.deepEqual(texts(), ["By Zoë & 小林!"]);
  call("new", { name: "Smoke.docx" });
});

test("takes typed paragraphs back, keeping their IDs, and splits one in two", () => {
  const [first] = render().blocks;
  call("edit", { blocks: [{ k: "p", id: first.id, r: [{ t: "Hello world" }] }] });
  assert.deepEqual(texts(), ["Hello world"]);
  // Return in the middle: the browser copies the paragraph, ID and all.
  const { result } = call("edit", { blocks: [{ k: "p", id: first.id, r: [{ t: "Hello" }] }, { k: "p", id: first.id, r: [{ t: "world" }] }] });
  const doc = render();
  assert.deepEqual(texts(doc), ["Hello", "world"]);
  assert.notEqual(doc.blocks[0].id, doc.blocks[1].id);
  assert.equal(doc.blocks[1].id, first.id, "the second half keeps the paragraph's ID");
  assert.deepEqual(result.labels, {});
});

test("formats a selection, splitting runs where it starts and ends", () => {
  const doc = render();
  const second = doc.blocks[1];
  call("format", { a: { p: second.id, o: 1 }, f: { p: second.id, o: 3 }, set: { b: true } });
  const after = render();
  const runs = after.blocks[1].r;
  assert.deepEqual(runs.map((run) => run.t), ["w", "or", "ld"]);
  assert.equal(after.runStyles[runs[1].s].b, true);
  assert.notEqual(after.runStyles[runs[0].s].b, true);
});

test("keeps formatting when unchanged runs come back", () => {
  const doc = render();
  const block = doc.blocks[1];
  call("edit", { blocks: [{ id: doc.blocks[0].id }, { k: "p", id: block.id, r: block.r.map((run) => ({ r: run.r, t: run.t })) }] });
  const after = render();
  assert.equal(after.runStyles[after.blocks[1].r[1].s].b, true);
});

test("styles, aligns and lists paragraphs", () => {
  const doc = render();
  const [first, second] = doc.blocks;
  call("style", { a: { p: first.id, o: 0 }, choice: "heading1" });
  call("paragraph", { a: { p: second.id, o: 0 }, set: { align: "center" } });
  call("list", { a: { p: second.id, o: 0 }, kind: "numbered" });
  const after = render();
  assert.equal(after.blocks[0].h, 1);
  assert.equal(after.blocks[1].s.a, "center");
  assert.equal(after.blocks[1].l, "1.");
});

test("relabels list items the page splits", () => {
  const doc = render();
  const item = doc.blocks[1];
  const { result } = call("edit", { blocks: [{ id: doc.blocks[0].id }, typed(item, "one"), typed(item, "two")] });
  assert.deepEqual(Object.values(result.labels).sort(), ["1.", "2."]);
});

test("undoes and redoes", () => {
  const before = texts();
  const doc = render();
  call("edit", { blocks: [typed(doc.blocks[0], "Changed"), ...doc.blocks.slice(1).map((block) => ({ id: block.id }))], step: true });
  assert.equal(texts()[0], "Changed");
  call("undo");
  assert.deepEqual(texts(), before);
  call("redo");
  assert.equal(texts()[0], "Changed");
});

test("inserts a table and edits it", () => {
  const doc = render();
  call("insertTable", { at: { p: doc.blocks.at(-1).id, o: 0 }, rows: 2, columns: 3 });
  let table = render().blocks.find((block) => block.k === "t");
  assert.equal(table.rows.length, 2);
  assert.equal(table.rows[0].c.length, 3);
  assert.equal(table.rows[0].c[0].pad.length, 4);
  assert.equal(table.rows[0].c[0].va, "top");
  assert.ok(table.rows[0].c[0].bd.t.w > 0);
  call("table", { cell: table.rows[0].c[0].id, op: "rowBelow" });
  table = render().blocks.find((block) => block.k === "t");
  assert.equal(table.rows.length, 3);
  const cell = table.rows[0].c[1];
  const paragraph = cell.b[0];
  const rows = table.rows.map((row) => ({ id: row.id, c: row.c.map((c) => ({ id: c.id, b: c === cell ? [{ k: "p", id: paragraph.id, r: [{ t: "Cell" }] }] : c.b.map((b) => ({ id: b.id })) })) }));
  const blocks = render().blocks.map((block) => (block.k === "t" ? { k: "t", id: block.id, rows } : { id: block.id }));
  call("edit", { blocks });
  table = render().blocks.find((block) => block.k === "t");
  assert.equal(table.rows[0].c[1].b[0].r[0].t, "Cell");
});

test("saves as a Word document and opens it again", () => {
  const { result, payload, state } = call("save", { format: "docx" });
  assert.equal(result.fileName, "Smoke.docx");
  assert.equal(state.edited, false);
  assert.equal(payload[0], 0x50);
  call("open", { name: "Smoke.docx" }, payload);
  const doc = render();
  assert.equal(doc.blocks[0].h, 1);
  assert.equal(texts(doc)[0], "Changed");
  assert.ok(doc.blocks.some((block) => block.k === "t"));
});

test("saves as Markdown and plain text", () => {
  const md = new TextDecoder().decode(call("save", { format: "md", keep: true }).payload);
  assert.ok(md.startsWith("# Changed"), md);
  const txt = new TextDecoder().decode(call("save", { format: "txt", keep: true }).payload);
  assert.ok(txt.startsWith("Changed\n"), txt);
});

test("opens Markdown as its source and edits it as rich text with its headings and emphasis", () => {
  const source = new TextEncoder().encode("# Title\n\nSome *emphasis* and **strength**.\n\n- one\n- two\n");
  const { result } = call("open", { name: "Notes.md" }, source);
  assert.equal(result.format, "md");
  assert.equal(result.isMarkdown, true);
  assert.equal(result.isText, true);
  assert.equal(call("text").result.text, "# Title\n\nSome *emphasis* and **strength**.\n\n- one\n- two");
  assert.equal(call("markdownMode", { mode: "rich" }).result.isText, false);
  const doc = render();
  assert.equal(doc.blocks[0].h, 1);
  const runs = doc.blocks[1].r;
  assert.equal(doc.runStyles[runs.find((run) => run.t === "emphasis").s].i, true);
  assert.equal(doc.blocks[2].l, "•");
});

test("keeps Markdown as text when its language is set to plain text", () => {
  const source = "# Title\n\nSome *text*.\n";
  call("open", { name: "Notes.md" }, new TextEncoder().encode(source));
  assert.equal(call("setLanguage", { language: "plainText" }).result.isText, true);
  assert.equal(call("text").result.text, source.trimEnd());
  assert.equal(new TextDecoder().decode(call("save", { keep: true }).payload), source);
});

test("reads text typed while a new drawing was on its way from the drawing it was typed on", () => {
  call("open", { name: "Notes.md" }, new TextEncoder().encode("one **two** three\n"));
  call("markdownMode", { mode: "rich" });
  const shown = render();
  const [block] = shown.blocks;
  const edit = (first) => call("edit", { drawing: shown.drawing, blocks: [
    { k: "p", id: block.id, r: block.r.map((run, index) => ({ r: run.r, t: index ? run.t : first })) },
  ] });
  call("format", { a: { p: block.id, o: 0 }, f: { p: block.id, o: 1 }, set: { i: true } });
  call("render", { shown: shown.drawing });
  edit("One ");
  const doc = render();
  assert.equal(doc.runStyles[doc.blocks[0].r.find((run) => run.t.includes("two")).s].b, true);
  assert.ok(doc.blocks[0].r.every((run) => run.t.includes("two") || !doc.runStyles[run.s]?.b));
});

test("keeps non-breaking spaces through an edit and a save", () => {
  call("new");
  const [block] = render().blocks;
  call("edit", { blocks: [typed(block, "10\u00a0km away")] });
  const { result, payload } = call("save", { keep: true });
  call("open", { name: result.fileName }, payload);
  assert.deepEqual(texts(), ["10\u00a0km away"]);
});

test("saving a cleared text file returns zero bytes", () => {
  call("open", { name: "Clear.txt" }, new TextEncoder().encode("Erase me"));
  call("setText", { text: "" });
  const { payload } = call("save", { keep: true });
  assert.deepEqual(payload, new Uint8Array(0));
  call("open", { name: "Clear.txt" }, payload);
  assert.equal(call("text").result.text, "");
});

test("opens source code in the code editor, colours it and saves it as it came", () => {
  const source = new TextEncoder().encode("let answer = 42 // the answer\r\n");
  const { result } = call("open", { name: "main.swift" }, source);
  assert.equal(result.isText, true);
  assert.equal(result.language, "swift");
  assert.equal(result.lineEnding, "crlf");
  const { result: text } = call("text");
  assert.equal(text.text, "let answer = 42 // the answer");
  const tokens = call("highlight", {}).result;
  assert.ok(tokens.length >= 3, JSON.stringify(tokens));
  call("setText", { text: "let answer = 43" });
  const out = new TextDecoder().decode(call("save").payload);
  assert.equal(out, "let answer = 43\r\n");
  assert.equal(call("save").result.fileName, "main.swift");
  assert.ok(call("symbols").result.includes("{"));
  const offered = call("suggest", { text: "let answer = 1\n    gu", caret: 21, indent: "    " }).result;
  const guard = offered.find((item) => item.label === "guard let");
  assert.ok(guard, JSON.stringify(offered));
  assert.deepEqual([guard.start, guard.end, guard.caret], [19, 21, 29]);
  assert.equal(guard.text, "guard let  else {\n        return\n    }");
  assert.deepEqual(call("suggest", { text: "an", caret: 2 }).result.map((item) => item.label).includes("answer"), false);
});

test("gives pictures' bytes to the page", () => {
  // The smallest PNG: one transparent pixel.
  const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="), (c) => c.charCodeAt(0));
  call("new", { name: "Pictures.docx" });
  const [first] = render().blocks;
  call("insertImage", { at: { p: first.id, o: 0 }, width: 10, height: 10 }, png);
  const doc = render();
  const picture = doc.blocks[0].r.find((run) => run.k === "img");
  assert.ok(picture, JSON.stringify(doc.blocks[0]));
  const { result, payload } = call("media", { id: picture.id });
  assert.equal(result.mime, "image/png");
  assert.equal(payload.length, png.length);
});

test("links text, comments on it and resolves tracked changes one at a time", () => {
  call("new", { name: "Review.docx" });
  const [first] = render().blocks;
  call("edit", { blocks: [{ k: "p", id: first.id, r: [{ t: "See the site for more." }] }] });
  const at = (o) => ({ p: first.id, o });

  call("link", { a: at(8), f: at(12), address: "example.com" });
  let runs = render().blocks[0].r;
  assert.deepEqual(runs.map((run) => run.t), ["See the ", "site", " for more."]);
  assert.equal(runs[1].href, "https://example.com");
  call("link", { a: at(8), f: at(12), address: "example.com/docs", text: "manual" });
  runs = render().blocks[0].r;
  assert.equal(runs[1].t, "manual");
  assert.equal(runs[1].href, "https://example.com/docs");
  call("unlink", { a: at(8), f: at(14) });
  assert.ok(render().blocks[0].r.every((run) => !run.href));
  assert.deepEqual(texts(), ["See the manual for more."]);

  let { result } = call("comment", { op: "add", a: at(0), f: at(3), text: "Why?", author: "Ada Lovelace" });
  assert.equal(result.comments.length, 1);
  assert.equal(result.comments[0].author, "Ada Lovelace");
  assert.equal(result.comments[0].quote, "See");
  assert.deepEqual([result.comments[0].a.o, result.comments[0].f.o], [0, 3]);
  const id = result.comments[0].id;
  result = call("comment", { op: "reply", id, text: "Because.", author: "Bo" }).result;
  assert.equal(result.comments[1].reply, true);
  result = call("comment", { op: "resolve", id, done: true }).result;
  assert.ok(result.comments.every((comment) => comment.done));
  result = call("comment", { op: "edit", id, text: "Why not?" }).result;
  assert.equal(result.comments[0].text, "Why not?");
  const reopened = call("open", { name: "Review.docx" }, call("save", { keep: true }).payload).result;
  assert.deepEqual(reopened.comments.map((comment) => comment.text), ["Why not?", "Because."]);
  assert.equal(reopened.comments[0].quote, "See");
  result = call("comment", { op: "delete", id: reopened.comments[0].id }).result;
  assert.equal(result.comments.length, 0);
  assert.deepEqual(texts(), ["See the manual for more."]);

  // Typing while changes are tracked: the page marks what went in and what came out.
  const block = render().blocks[0];
  const reference = block.r[0].r;
  call("edit", { author: "Ada", blocks: [{ k: "p", id: block.id, r: [
    { r: reference, t: "See " }, { r: reference, t: "the ", rv: "del" }, { r: reference, t: "our ", rv: "ins" }, { r: reference, t: "manual for more." },
  ] }] });
  runs = render().blocks[0].r;
  assert.deepEqual(runs.map((run) => run.rev?.k ?? ""), ["", "del", "ins", ""]);
  assert.equal(runs[1].rev.a, "Ada");
  const here = (o) => ({ p: render().blocks[0].id, o });
  call("revision", { accept: false, a: here(5) });
  assert.deepEqual(texts(), ["See the our manual for more."]);
  assert.deepEqual(render().blocks[0].r.map((run) => run.rev?.k ?? ""), ["", "ins", ""]);
  call("revision", { accept: true, a: here(4), f: here(12) });
  assert.deepEqual(texts(), ["See the our manual for more."]);
  assert.equal(call("info").result.hasRevisions, false);

  // Pasted text brings its own look and links.
  const plain = render().blocks[0];
  call("edit", { blocks: [{ k: "p", id: plain.id, r: [
    { r: plain.r[0].r, t: "See " }, { r: plain.r[0].r, t: "bold", p: { b: true }, href: "example.org" }, { r: plain.r[0].r, t: " text", href: "" },
  ] }] });
  const doc = render();
  runs = doc.blocks[0].r;
  assert.equal(doc.runStyles[runs[1].s].b, true);
  assert.equal(runs[1].href, "https://example.org");
  assert.ok(!runs[2].href);
});

test("tracks paragraphs joined and split, and settles each mark on its own", () => {
  call("new", { name: "Marks.docx" });
  const [first] = render().blocks;
  const second = "11111111-2222-4333-8444-555555555555";
  const third = "22222222-3333-4444-8555-666666666666";
  // Two paragraphs split off the first while changes are tracked: their marks went in.
  call("edit", { author: "Ada", blocks: [
    { k: "p", id: first.id, nid: second, mrv: "ins", r: [{ t: "One" }] },
    { k: "p", id: first.id, nid: third, mrv: "ins", r: [{ t: "Two" }] },
    { k: "p", id: first.id, r: [{ t: "Three" }] },
  ] });
  let blocks = render().blocks;
  assert.deepEqual(blocks.map((block) => block.rev?.k), ["ins", "ins", undefined]);
  // Rejecting the mark at the end of the first joins it to the second; the other stays a change.
  call("revision", { accept: false, a: { p: blocks[0].id, o: 3 } });
  assert.deepEqual(texts(), ["OneTwo", "Three"]);
  blocks = render().blocks;
  assert.equal(blocks[0].rev?.k, "ins");
  call("revision", { accept: true, a: { p: blocks[0].id, o: 6 } });
  assert.deepEqual(texts(), ["OneTwo", "Three"]);
  blocks = render().blocks;
  assert.equal(blocks[0].rev, undefined);
  // A mark taken out stays until it is accepted, and a selection through it settles it.
  call("edit", { author: "Ada", blocks: [{ k: "p", id: blocks[0].id, mrv: "del", r: [{ t: "OneTwo" }] }, { id: blocks[1].id }] });
  blocks = render().blocks;
  assert.equal(blocks[0].rev?.k, "del");
  assert.deepEqual(texts(), ["OneTwo", "Three"]);
  call("revision", { accept: true, a: { p: blocks[0].id, o: 2 }, f: { p: blocks[1].id, o: 1 } });
  assert.deepEqual(texts(), ["OneTwoThree"]);
});

test("tracks browser text replacements across a save and rejects them without losing Unicode", () => {
  call("new", { name: "Review.docx" });
  const id = render().blocks[0].id;
  const replace = (t) => call("edit", { author: "Ada", trackText: true, blocks: [{ k: "p", id, r: [{ t }] }] });
  replace("A😄B");
  call("trackChanges", { on: true });
  replace("A楽B");
  const runs = render().blocks[0].r;
  assert.deepEqual(runs.map((r) => r.rev?.k), [undefined, "del", "ins", undefined]);
  call("open", { name: "Review.docx" }, call("save", { keep: true }).payload);
  call("revisions", { accept: false });
  assert.deepEqual(texts(), ["A😄B"]);
});

test("only confirms the revision written to disk and keeps restored drafts edited", () => {
  const name = "Draft.docx";
  call("new", { name });
  const [p] = render().blocks;
  const edit = t => call("edit", { blocks: [{ k: "p", id: p.id, r: [{ t }] }] });
  edit("First");
  const first = call("save", { keep: true });
  assert.equal(first.state.edited, true);
  edit("Second");
  assert.equal(call("saved", { revision: first.result.revision }).result, false);
  assert.equal(call("info").state.edited, true);
  const second = call("save", { keep: true });
  assert.equal(call("saved", { revision: second.result.revision }).state.edited, false);
  call("open", { name, draft: true }, second.payload);
  const draft = call("save", { keep: true });
  call("open", { name, draft: true }, first.payload);
  assert.equal(call("saved", { revision: draft.result.revision }).result, false);
  assert.equal(call("render").state.edited, true);
  assert.deepEqual(texts(), ["First"]);
});

test("fills an inline child without replacing its parent or locked sibling", () => {
  const name = "NestedInline.docx";
  const { result } = call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [field, locked] = result.forms;
  assert.equal(engine.call({ cmd: "fillForm", id: locked.id, value: "?" }).response.ok, false);
  call("fillForm", { id: field.id, value: "Ana" });
  assert.deepEqual(texts(), ["By Ana!"]);
  call("undo");
  assert.deepEqual(texts(), ["By Guest!"]);
  call("redo");
  const saved = call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(saved.result.forms.filter(f => !f.id.startsWith("property/")).map(f => f.value), ["Ana", "!"]);
  assert.deepEqual(texts(), ["By Ana!"]);
});

test("reopens a formatted legacy date as a calendar value", () => {
  const name = "LegacyDate.docx";
  const { result } = call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [field] = result.forms;
  assert.equal(field.value, "2024-02-27");
  call("fillForm", { id: field.id, value: "2024-02-29" });
  const saved = call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(saved.result.forms[0].value, "2024-02-29");
  assert.deepEqual(texts(), ["29/02/2024"]);
});

test("refreshes local, full and relative list references", () => {
  const name = "ListRefs.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("updateFields", { count: 1 });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(texts().slice(2), ["a", "Part 1.a", "a", "1.a", "a above", "Next", "Part 1.a"]);
});

test("settles moved paragraph breaks and preserves adjacent text", () => {
  const name = "MultiMove.docx";
  const bytes = new Uint8Array(readFileSync(new URL(name, import.meta.url)));
  for (const accept of [true, false]) {
    const { result } = call("open", { name }, bytes);
    call("structure", { id: result.structure[0].id, accept });
    const reopened = call("open", { name }, call("save", { keep: true }).payload);
    assert.equal(reopened.result.structure.length, 0);
    assert.deepEqual(texts(), accept ? ["AB", "CX", "YD"] : ["AX", "YB", "CD"]);
  }
});

test("reviews named move ranges as a pair and leaves other changes pending", () => {
  const name = "PairedMove.docx";
  const bytes = new Uint8Array(readFileSync(new URL(name, import.meta.url)));
  for (const accept of [true, false]) {
    const { result } = call("open", { name }, bytes);
    assert.equal(result.structure.length, 1);
    call("structure", { id: result.structure[0].id, accept });
    assert.equal(call("info").result.structure.length, 0);
    call("undo");
    assert.equal(call("info").result.structure.length, 1);
    call("redo");
    call("open", { name }, call("save", { keep: true }).payload);
    assert.deepEqual(texts(), accept ? ["", "TextLater"] : ["Text", "Later"]);
    assert.equal(render().blocks[1].r.at(-1).rev.k, "ins");
  }
});

test("protects bookmarks and formatting while tracking edits beside a tab", () => {
  const name = "TrackedOnly.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [{ id, r }] = render().blocks;
  const runs = r.map(({ r, m, t, k }) => ({ r, m, t, k }));
  const edit = (r) => engine.call({ cmd: "edit", author: "Ada", trackText: true, blocks: [{ k: "p", id, r }] }).response;
  assert.equal(edit([{ ...runs[0], p: { b: true } }, ...runs.slice(1)]).ok, false);
  assert.equal(edit([{ ...runs[0], m: [] }, ...runs.slice(1)]).ok, false);
  assert.equal(edit([{ ...runs[0], t: "Hello!" }, ...runs.slice(1)]).ok, true);
  call("open", { name }, call("save", { keep: true }).payload);
  const [saved] = render().blocks;
  assert.equal(saved.r[1].rev.k, "ins");
  assert.equal(saved.r[1].t, "!");
  assert.equal(saved.r[2].k, "tab");
  assert.equal(saved.r[0].m.length, 1);
  assert.equal(saved.r[2].m.length, 1);
});

test("fills a protected form, rejects body edits and reopens with the answer", () => {
  const name = "Protected.docx";
  const bytes = new Uint8Array(readFileSync(new URL(name, import.meta.url)));
  const { result } = call("open", { name }, bytes);
  assert.equal(result.allowsTyping, false);
  const id = render().blocks[0].id;
  assert.equal(engine.call({ cmd: "edit", blocks: [{ k: "p", id, r: [{ t: "Overwrite" }] }] }).response.ok, false);
  assert.equal(result.forms[0].value, "Guest");
  call("fillForm", { id: result.forms[0].id, value: "Ada & José" });
  call("undo");
  assert.equal(call("info").result.forms[0].value, "Guest");
  call("redo");
  const reopened = call("open", { name }, call("save", { keep: true }).payload).result;
  assert.equal(reopened.forms[0].value, "Ada & José");
  assert.equal(reopened.allowsTyping, false);
  call("stopProtection");
  assert.equal(call("open", { name }, call("save", { keep: true }).payload).result.allowsTyping, true);
});

test("allows table typing in a free section and keeps the next section protected", () => {
  const name = "ProtectedSections.docx";
  const { result } = call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  assert.equal(result.allowsTyping, true);
  const [table, boundary, locked] = render().blocks;
  const row = table.rows[0], cell = row.c[0];
  const paragraph = { k: "p", id: cell.b[0].id, r: [{ t: "Updated" }] };
  const rows = [{ id: row.id, c: [{ id: cell.id, b: [paragraph] }] }];
  const blocks = [{ k: "t", id: table.id, rows }, { id: boundary.id }, { id: locked.id }];
  call("edit", { blocks });
  const invalid = [ ...blocks.slice(0, 2), { k: "p", id: locked.id, r: [{ t: "Overwrite" }] } ];
  assert.equal(engine.call({ cmd: "edit", blocks: invalid }).response.ok, false);
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks;
  assert.equal(saved[0].rows[0].c[0].b[0].r[0].t, "Updated");
  assert.equal(saved[2].r[0].t, "Locked");
});

test("keeps horizontal-in-vertical runs grouped with optional compression", () => {
  const name = "Upright.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  assert.deepEqual(blocks.map(b => b.r[1].rotatedCompression), [false, true]);
  assert.deepEqual(blocks[0].r[1].pc.map(part => part.t), ["20", "26"]);
  blocks[0].r[0].t = "令和";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render();
  assert.equal(saved.sections[0].td, "tbRlV");
  assert.equal(saved.blocks[0].r.map(r => r.t).join(""), "令和2026月");
  assert.deepEqual(saved.blocks.map(b => b.r[1].rotatedCompression), [false, true]);
});

test("groups Word two-in-one text across styles without counting the brackets", () => {
  const name = "Combined.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  const runs = blocks[0].r;
  const lines = run => run.rows.map(row => row.map(part => part.t).join(""));
  assert.equal(runs.length, 4);
  assert.deepEqual(lines(runs[1]), ["東京", "大阪"]);
  assert.equal(runs[1].brackets, "()");
  assert.notEqual(runs[1].rows[0][0].s, runs[1].rows[1][0].s);
  assert.deepEqual(lines(runs[2]), ["𠮷野", "家"]);
  assert.equal(runs[3].rows, undefined);
  runs[0].t = "See";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks[0].r;
  assert.equal(saved.map(r => r.t).join(""), "See東京大阪𠮷野家today");
  assert.deepEqual(lines(saved[1]), lines(runs[1]));
  assert.deepEqual(lines(saved[2]), lines(runs[2]));
});

test("keeps all four emphasis styles and explicit cancellation after editing", () => {
  const name = "Emphasis.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  blocks[0].r[0].t = "京都";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render();
  assert.equal(saved.blocks[0].r[0].t, "京都");
  assert.deepEqual(saved.blocks.map(b => saved.runStyles[b.r[0].s].em), ["dot", "circle", "comma", "underDot", "none"]);
});

test("keeps phonetic readings out of the base text across surrounding edits", () => {
  const name = "Ruby.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks, runStyles } = render();
  const runs = blocks[0].r;
  const guide = runs[1];
  assert.equal(guide.k, "tok");
  assert.equal(guide.t, "東京");
  assert.equal(guide.ruby.t, "とうきょう");
  assert.equal(guide.ruby.raise, 24);
  assert.equal(runStyles[guide.s].z, 24);
  assert.equal(runStyles[guide.ruby.s].z, 10);
  runs[0].t = "See";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks[0].r;
  assert.equal(saved.map(r => r.t).join(""), "See東京today");
  assert.equal(saved[1].ruby.t, guide.ruby.t);
});

test("preserves independent East Asian letter and digit spacing across run edits", () => {
  const name = "AutoSpace.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  const flags = rows => rows.map(({ s }) => [s.spaceLatin, s.spaceDigits]);
  assert.deepEqual(flags(blocks), [[false, false], [true, false], [false, true], [true, true]]);
  blocks[1].r[1].t = "Book";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks;
  assert.deepEqual(flags(saved), flags(blocks));
  assert.equal(saved[1].r.map(r => r.t).join(""), "東Book東1東");
});

test("keeps paragraph pagination settings after replacing text across pages", () => {
  const name = "LongParagraph.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  assert.equal(blocks[0].kl, true);
  assert.equal(blocks[1].wc, true);
  assert.equal(blocks[2].wc, false);
  const run = blocks[1].r[0];
  const expected = run.t.slice(0, 1570) + "Edited" + run.t.slice(2130);
  run.t = expected;
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks;
  assert.equal(saved.length, 3);
  assert.equal(saved[1].r.map(r => r.t).join(""), expected);
  assert.equal(saved[0].kl, true);
  assert.equal(saved[1].wc, true);
  assert.equal(saved[2].wc, false);
});

test("preserves positioned table anchors, clearances and overlap settings after cell edits", () => {
  const name = "TableWrap.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  const common = { gaps: [6, 9, 12, 18], overlap: false };
  assert.deepEqual(blocks[0].position, { ...common, horizontal: "margin", vertical: "text", xSpec: "right", x: 0, y: 12 });
  assert.deepEqual(blocks[3].position, { ...common, horizontal: "page", vertical: "page", x: 50, y: 240 });
  blocks[0].rows[0].c[0].b[0].r[0].t = "Edited";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks;
  assert.equal(saved[0].rows[0].c[0].b[0].r[0].t, "Edited");
  assert.deepEqual(saved[0].position, blocks[0].position);
  assert.deepEqual(saved[3].position, blocks[3].position);
});

test("keeps active equation array points on boxed operators and runs across save", () => {
  const name = "EquationArray.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const verify = () => {
    const lines = render().blocks[0].r[0].math.c[0].c;
    assert.deepEqual(lines.map(line => line.c.filter(node => node.alignmentPoint).map(node => node.k)),
      [["box"], ["r"], [], [], [], []]);
    assert.equal(lines[5].c[0].c[0].t, "4&=5");
  };
  verify();
  call("open", { name }, call("save", { keep: true }).payload);
  verify();
});

test("keeps Word table headers with their data and respects paragraph keep chains", () => {
  const name = "KeptRows.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const verify = () => {
    const { rows } = render().blocks[20];
    assert.deepEqual(rows.filter(row => row.keepGroup).map(row => row.keepGroup), [4, 3]);
    assert.equal(rows.filter(row => row.hd).length, 2);
    assert.ok(rows.every(row => !row.keepRows));
  };
  verify();
  call("open", { name }, call("save", { keep: true }).payload);
  verify();
});

test("uses a saved Word page start only on the unedited paragraph", () => {
  const name = "SavedPagination.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  let { blocks } = render();
  assert.equal(blocks[23].renderedPage, 1);
  assert.equal(blocks[23].pb, undefined);
  call("open", { name }, call("save", { keep: true }).payload);
  blocks = render().blocks;
  assert.equal(blocks[23].renderedPage, 1);
  blocks[23].r[0].t = "Changed";
  call("edit", { blocks });
  assert.equal(render().blocks[23].renderedPage, undefined);
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(render().blocks[23].renderedPage, undefined);
});

test("applies Word matrix alignment and explicit spacing to the actual column count", () => {
  const name = "Matrix.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const matrix = render().blocks[0].r[0].math.c[0];
  assert.equal(matrix.p.baseJc, "top");
  assert.deepEqual(matrix.grid, { align: ["right", "left"], rowEm: 0, rowPt: 12, colEm: 0, colPt: 18, advance: 60 });
});

test("uses the Office math alphabet without rewriting the source letters", () => {
  const name = "MathAlphabets.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const runs = () => render().blocks.map(b => b.r[0].math.c[0]);
  const before = runs();
  assert.deepEqual(before.map(r => r.glyphs), [
    "ℂℍℕℙℚℝℤ𝕩𝟚", "ℬℰℱℋℒℐℳℛℯℊℴ", "ℭℌℑℜℨ𝔞𝔟𝔠", "𝘼𝙭𝟭𝞫", "𝚃𝚡𝟶𝟷", "𝐙𝛂𝛀𝟗", "𝒙𝝏𝜽", undefined,
  ]);
  assert.equal(before[0].c[0].t, "CHNPQRZx2");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(runs(), before);
});

test("preserves hidden sides and all four strike directions on equation boxes", () => {
  const name = "EquationBorders.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const properties = () => render().blocks.map(b => b.r[0].math.c[0].p ?? {});
  const before = properties();
  assert.deepEqual(before[1], { hideTop: "1", hideBot: "0", hideLeft: "1" });
  for (const [i, side] of ["H", "V", "BLTR", "TLBR"].entries()) {
    assert.equal(before[i + 2]["strike" + side], "1");
  }
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(properties(), before);
});

test("retains all 33 Office Math trees when editing alongside an equation", () => {
  const name = "Equations.docx";
  const fixture = new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url);
  call("open", { name }, new Uint8Array(readFileSync(fixture)));
  const { blocks } = render();
  const equations = blocks => blocks.flatMap(b => b.r ?? []).filter(r => r.eq).map(r => r.math);
  const before = equations(blocks);
  assert.equal(before.length, 33);
  assert.equal(before[0].k, "oMath");
  assert.equal(before[32].k, "oMathPara");
  for (const kind of ["nary", "f", "m", "eqArr", "acc", "rad", "phant", "sPre"]) {
    assert.ok(JSON.stringify(before).includes('"k":"' + kind + '"'));
  }
  blocks[1].r[2].t = " edited";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks;
  assert.equal(saved[1].r[2].t, " edited");
  assert.deepEqual(equations(saved), before);
});

test("distinguishes inline and display sums and retains manual break properties", () => {
  const name = "EquationBreaks.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  assert.equal(blocks[0].r[1].math.k, "oMath");
  assert.equal(blocks[1].r[0].math.k, "oMathPara");
  const breaks = blocks => blocks.slice(3).map(b => b.r[0].math.c[0].c[1].p);
  const expected = [
    { brk: "1", alnAt: "1" }, { brk: "1", alnAt: "3" }, { brk: "1" },
    { brk: "1", alnAt: "99" }, { opEmu: "1", brk: "1", alnAt: "2" },
  ];
  assert.deepEqual(breaks(blocks), expected);
  blocks[0].r[0].t = "After";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = render().blocks;
  assert.equal(saved[0].r[0].t, "After");
  assert.deepEqual(breaks(saved), expected);
});

test("keeps Word operator break settings without changing the equation text", () => {
  for (const [name, options] of [
    ["BreakAfter.docx", { brkBin: "after", wrapRight: "1" }],
    ["BreakRepeat.docx", { brkBin: "repeat", brkBinSub: "+-", wrapIndent: "480" }],
    ["BreakMinus.docx", { brkBin: "repeat", brkBinSub: "-+", wrapIndent: "240" }]
  ]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    blocks[0].r[0].t = "Edited";
    call("edit", { blocks });
    call("open", { name }, call("save", { keep: true }).payload);
    const saved = render().blocks;
    assert.equal(saved[0].r[0].t, "Edited");
    assert.deepEqual(saved[1].r[0].math.p, { jc: "left", ...options });
    assert.equal(saved[1].r[0].math.c[0].c[1].c[0].t, "-c");
    assert.equal(saved[4].r[0].t, blocks[4].r[0].t);
  }
});

test("uses Word math defaults only for display equations and retains overrides through editing", () => {
  for (const [name, align] of [["MathDefaults.docx", "right"], ["MathParagraph.docx", "left"]]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    blocks[0].r[0].t = "Edited";
    call("edit", { blocks });
    call("open", { name }, call("save", { keep: true }).payload);
    const saved = render().blocks;
    assert.equal(saved[0].r[0].t, "Edited");
    assert.equal(saved[0].r[1].math.c[0].p.limLoc, undefined);
    assert.equal(saved[0].r[1].math.c[1].p?.smallFrac, undefined);
    const display = saved[1].r[0].math, local = saved[2].r[0].math;
    assert.equal(display.p.jc, align);
    assert.equal(display.c[0].c[4].p.smallFrac, "1");
    assert.equal(local.p.jc, "center");
    const limits = eq => eq.c[0].c.filter(n => n.k === "nary").map(n => n.p.limLoc);
    assert.deepEqual(limits(display), ["subSup", "undOvr"]);
    assert.deepEqual(limits(local), ["undOvr", "subSup"]);
  }
});

test("keeps Word drawing effects, group frames and linked text areas through editing", () => {
  const name = "shapes.docx";
  const fixture = new URL("../../../Apple/LibrettoTests/Resources/Rendering/" + name, import.meta.url);
  call("open", { name }, new Uint8Array(readFileSync(fixture)));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks } = render();
    const objects = blocks.flatMap(b => b.r ?? []).filter(r => r.obj);
    assert.equal(objects.length, 12);
    assert.equal(objects[0].shape.grad.stops.length, 3);
    assert.equal(objects[0].shape.shadow.b, 6);
    assert.equal(objects[4].shape.rot, 30);
    assert.equal(objects[5].shape.fh, true);
    assert.equal(objects[6].shape.td, "up");
    assert.deepEqual(objects[9].group.shapes.map(s => s.g), ["ellipse", "triangle", "diamond"]);
    assert.deepEqual(objects[10].shape.previousBoxes, []);
    const [[width, height]] = objects[11].shape.previousBoxes;
    assert.ok(Math.abs(width - 115.2) < 0.01 && Math.abs(height - 32.4) < 0.01);
    if (pass) assert.equal(blocks[0].r[0].t, "Edited title");
    else {
      blocks[0].r[0].t = "Edited title";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("resolves guide-based Word arcs after a text edit", () => {
  const name = "ArcSector.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  blocks[0].r[0].t = "Updated";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const path = render().blocks[1].r[0].shape.outline.e;
  assert.deepEqual(path[0], ["M", 1, 0.5]);
  const curves = path.filter(e => e[0] === "C");
  assert.ok(curves[0][2] > 0.5 && curves.some(e => e[1] < 0.01));
  assert.ok(Math.abs(curves.at(-1)[1] - 0.5) < 1e-8 && Math.abs(curves.at(-1)[2]) < 1e-8);
  assert.deepEqual(path.slice(-2), [["L", 0.5, 0.5], ["Z"]]);
});

test("keeps pictures and charts inside a group across edits", () => {
  const name = "MixedGroup.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  blocks[0].r[0].t = "Edited";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const [picture, graph] = render().blocks[1].r[0].group.shapes;
  assert.equal(picture.media.id, "dot");
  assert.deepEqual(picture.frame, [0, 0, 100, 100]);
  assert.deepEqual(graph.frame, [100, 0, 200, 200]);
  assert.deepEqual(graph.media.chart.xTicks, [8, 6, 4, 2, 0]);
});

test("keeps chart descriptions and decorative flags through a save", () => {
  const name = "ChartDescriptions.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  blocks[0].r[0].t = "Edited";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const [, labelled, decorative] = render().blocks;
  assert.equal(labelled.r[0].alt, "Market share");
  assert.equal(decorative.r[0].decorative, true);
  assert.equal(decorative.r[0].alt, undefined);
});

test("edits embedded Office content without changing shared cells or formula fields", () => {
  const name = "EmbeddedOffice.docx";
  const fields = () => call("info").result.forms.filter(f => f.id.startsWith("embedded/"));
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const items = fields();
  assert.deepEqual(items.map(f => f.value), ["Guest", "Cell", "Cell", "4", "Welcome"]);
  assert.equal(engine.call({ cmd: "fillForm", id: items[3].id, value: "=123" }).response.ok, false);
  const edits = [" Zoë & 小林 ", "Solo", "Cell", "-3.75", "Bonjour"];
  for (const i of [0, 1, 3, 4]) call("fillForm", { id: items[i].id, value: edits[i] });
  call("undo");
  assert.equal(fields()[4].value, "Welcome");
  call("redo");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(fields().map(f => f.value), edits);
});

test("keeps SmartArt run overrides, spacing and soft breaks after a Word save", () => {
  const name = "RichSmartArt.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const label = render().blocks[1].r[0].group.shapes[1];
  assert.equal(label.text, "Step 1\nPlan\nDraft");
  const [first, second] = label.paras;
  assert.equal(first.al, "center");
  assert.equal(first.sa, 2.5);
  assert.deepEqual(first.runs, [
    { t: "Step ", b: true, z: 13, f: "Georgia" },
    { t: "1", i: true, c: "FFDC72", z: 13, f: "Georgia" },
  ]);
  assert.equal(second.runs[0].u, true);
  assert.equal(second.runs[1].t, "\n");
  assert.equal(second.runs[2].z, 9.5);
});

test("places mirrored SmartArt groups in their declared canvas after reopen", () => {
  const name = "SmartGroups.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const { w, h, shapes } = render().blocks[1].r[0].group;
  assert.deepEqual([w, h], [300, 200]);
  assert.deepEqual(shapes.map(s => s.frame), [[105, 85, 90, 30], [200, 70, 80, 60], [20, 70, 80, 60]]);
  assert.ok(shapes.every(s => s.fh));
  assert.equal(shapes[1].fs, 14);
  assert.equal(shapes[2].tc, "FFFFFF");
});

test("routes cached SmartArt elbows and curves through Word adjustments", () => {
  const name = "Connectors.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const [elbow, curve, down] = render().blocks[1].r[0].diagram;
  assert.deepEqual(elbow.outline.e, [["M", 0, 0], ["L", 0.25, 0], ["L", 0.25, 1], ["L", 1, 1]]);
  assert.deepEqual(curve.outline.e.map(e => e[0]), ["M", "Q", "Q", "Q", "Q"]);
  assert.deepEqual(down.directions, [1, 0, 0, 1]);
  assert.equal(down.outline.e[2][2], 0.6);
});

test("places SmartArt parents above ordered children and keeps the diagram after save", () => {
  const name = "SmartHierarchy.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const shapes = render().blocks[1].r[0].diagram;
  const nodes = shapes.filter(s => s.text);
  assert.deepEqual(nodes.map(s => s.text), ["Orchestra", "Brass", "Strings"]);
  assert.equal(shapes.filter(s => s.g === "line").length, 4);
  assert.equal(nodes[0].fill, "185A79");
  assert.ok(nodes[0].frame[1] < nodes[1].frame[1]);
  assert.equal(nodes[0].frame[0], (nodes[1].frame[0] + nodes[2].frame[0]) / 2);
});

test("draws custom error bars and a quadratic trend on columns after saving", () => {
  const name = "ChartTrends.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const chart = render().blocks[1].r[0].chart;
  assert.deepEqual(chart.yTicks, [0, 2.5, 5, 7.5, 10]);
  const lines = chart.series[0].segments;
  assert.ok([0.5, 0.2, 0.5, 0.5].every((v, i) => Math.abs(lines[1][i] - v) < 1e-10));
  assert.ok(lines.slice(3).some(([x, y]) => Math.abs(x - 0.5) < 1e-8 && Math.abs(y - 0.4) < 1e-8));
});

test("resolves point, series and chart data labels", () => {
  for (const [name, expected] of [
    ["ChartLabels.docx", ["A / 40%", "B / 25%", "C / 20%", "Other"]],
    ["ValueLabels.docx", ["R1=10.00", "R1=-5.00", "R1=20.00", "R1=15.00", "R1=8.00"]],
  ]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { labels, yTickLabels } = render().blocks[1].r[0].chart;
    assert.deepEqual(labels.map(item => item[0]), expected);
    if (name === "ValueLabels.docx") {
      assert.deepEqual(labels.map(item => item[4]), [-1, 1, -1, -1, -1]);
      assert.deepEqual(yTickLabels, ["($5.00)", "$1.25", "$7.50", "$13.75", "$20.00"]);
    }
  }
});

test("reads series and point gradients alongside solid overrides", () => {
  const name = "Gradients.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [series] = render().blocks[1].r[0].chart.series;
  assert.deepEqual(series.grad.lin, [90, 1]);
  assert.deepEqual(series.grad.stops[0], [0, "002AC4", 1]);
  assert.deepEqual(series.pg[1].path, [0.5, 0.5, 0.5, 0.5]);
  assert.deepEqual(series.pg[1].stops[1], [1, "FE4C10", 0.8]);
  assert.equal(series.pc[3], "923583");
});

test("uses the native chart intervals for automatic positive axes", () => {
  assert.deepEqual(automaticTicks(10), [0, 2, 4, 6, 8, 10]);
  assert.deepEqual(automaticTicks(12), [0, 2.5, 5, 7.5, 10, 12.5]);
  assert.deepEqual(automaticTicks(0), [0, 0.2, 0.4, 0.6, 0.8, 1]);
  assert.deepEqual(automaticTicks(76), [0, 20, 40, 60, 80]);
});

test("preserves styled Word chart title paragraphs and manual placement", () => {
  const name = "Heading.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { heading } = render().blocks[1].r[0].chart;
  assert.deepEqual(heading.frame.map(Math.round), [24, 8, 162, 40]);
  assert.equal(heading.inset, 45);
  assert.equal(heading.fill, "F5F8FF");
  assert.equal(heading.border, "89A3D8");
  assert.deepEqual(heading.lines, [
    { advance: 19, runs: [
      ["Quarterly ", 14, "254876", true, false, "Georgia"],
      ["sales", 11, "1C7048", false, true, ""],
    ] },
    { advance: 12, runs: [["USD millions", 9, "873821", false, true, ""]] },
  ]);
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(render().blocks[1].r[0].chart.heading, heading);
});

test("places Word legend overlays without renumbering hidden keys", () => {
  const name = "Legend.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.equal(chart.legend, "tr");
  assert.equal(chart.series.length, 3);
  const layout = chart.legendLayout;
  assert.deepEqual(layout.entries.map(key => key[0]), [0, 2]);
  assert.deepEqual(layout.entries.map(key => key.slice(4)), [
    [10, "235A91", true, false, "Georgia"], [10, "992244", false, true, "Georgia"],
  ]);
  assert.deepEqual(layout.frame.map(Math.round), [207, 20, 75, 38]);
  assert.equal(layout.inset, 0);
  assert.equal(layout.fill, "F4F5F9");
  assert.equal(layout.border, "777799");
  const saved = call("save", { keep: true });
  call("open", { name }, saved.payload);
  assert.deepEqual(render().blocks[1].r[0].chart.legendLayout, layout);
});

test("keeps Word pie and bar splits with category colors and percentages", () => {
  for (const [name, indices, combined] of [
    ["PieOfPie.docx", [0, 1, 2, 5, 3, 4], "12%"],
    ["BarOfPie.docx", [0, 2, 3, 5, 1, 4], "23%"],
  ]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const chart = render().blocks[1].r[0].chart;
    assert.deepEqual(chart.pieFaces.map(f => f[1]), indices);
    assert.equal(chart.pieSplit.color, "63676E");
    assert.equal(chart.pieSplit.lines.length, 2);
    assert.equal(chart.series[0].pc[4], "257F40");
    assert.deepEqual(chart.labels.map(l => l[0]), ["40%", "18%", "30%", "7%", "5%", combined]);
    assert.ok(chart.labels[4][1] > 0.6);
    assert.equal(chart.pieFaces[5].length === 11, name === "BarOfPie.docx");
    const saved = call("save", { keep: true });
    call("open", { name }, saved.payload);
    assert.deepEqual(render().blocks[1].r[0].chart.pieFaces, chart.pieFaces);
  }
});

test("retains external pie labels, manual coordinates and styled leaders", () => {
  const name = "PieLeaders.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.ok(chart.outsideLabels);
  const moved = chart.labels[1];
  assert.ok(Math.abs(moved[5] - 246) < 0.001);
  assert.deepEqual(moved.slice(6, 9), [-12, true, false]);
  assert.ok(moved[9] > 0.6 && moved[10] > 0.7);
  assert.deepEqual(moved.slice(11), ["35618D", 1.25]);
  const saved = call("save", { keep: true });
  call("open", { name }, saved.payload);
  assert.deepEqual(render().blocks[1].r[0].chart.labels, chart.labels);
});

test("projects tilted, rotated and exploded Word pie slices with their labels", () => {
  const name = "Pie3D.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  const tops = chart.pieFaces.filter(face => !face[2]);
  assert.equal(tops.length, 5);
  assert.ok(chart.pieFaces.some(face => face[2] > 0));
  assert.ok(chart.pieFaces.every(face => face.slice(3).every(n => n >= 0 && n <= 1)));
  assert.equal(chart.series[0].pc[1], "CE421D");
  assert.deepEqual(chart.labels.map(label => label[0]), ["15%", "30%", "20%", "25%", "10%"]);
  assert.ok(chart.labels[1][1] > 0.59 && chart.labels[1][2] > 0.6);
  const saved = call("save", { keep: true });
  call("open", { name }, saved.payload);
  assert.deepEqual(render().blocks[1].r[0].chart.pieFaces, chart.pieFaces);
});

test("projects surface chart value bands using the document palette", () => {
  const name = "Surface.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.equal(chart.kind, "surface");
  assert.deepEqual(chart.surface.colors, ["25448C", "199AC1", "80D8AD", "FFAD48"]);
  assert.deepEqual(chart.surface.ranges, ["0–2", "2–4", "4–6", "6–8"]);
  assert.deepEqual(new Set(chart.surface.marks.map(m => m[0])), new Set([0, 1, 2, 3]));
  assert.ok(chart.surface.marks.every(m => m.length >= 7 && m.slice(1).every(v => v >= -1e-9 && v <= 1 + 1e-9)));
  assert.equal(chart.surface.labels.length, 10);
});

test("keeps volume separate from stock prices and skips incomplete quotes", () => {
  const name = "Stock.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.deepEqual(chart.yTicks, [0, 25, 50, 75, 100]);
  assert.deepEqual(chart.secondaryTicks, [0, 2, 4, 6, 8]);
  assert.equal(chart.series[1].k, "stock");
  assert.equal(chart.candles.length, 3);
  assert.deepEqual(chart.candles[0], { index: 0, high: 1, low: 0.125, open: 0.25, close: 0.75, width: 0.5, fill: "22AA66" });
  assert.equal(chart.candles[1].fill, "CC3344");
  assert.equal(chart.candles[2].open, chart.candles[2].close);
});

test("keeps cylinder caps, pointed cones, stacked tapers and truncated pyramids", () => {
  const name = "SolidCharts.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const marks = render().blocks.slice(1).map(p => p.r[0].chart.surface.marks);
  assert.deepEqual(marks.map(faces => faces.filter(m => m.length > 9).length), [4, 3, 4, 0]);
  assert.deepEqual(marks.map(faces => faces.some(m => m.length === 7)), [true, true, true, false]);
  for (const faces of marks) {
    assert.ok(faces.every(([, ...points]) => points.every(v => v >= -1e-9 && v <= 1 + 1e-9)));
  }
});

test("projects Word 3D columns, stacked bars, line ribbons and areas on reopen", () => {
  const name = "DepthCharts.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const charts = render().blocks.slice(1).map(p => p.r[0].chart);
  assert.deepEqual(charts.map(c => c.kind), ["column", "bar", "line", "area"]);
  assert.deepEqual(charts.map(c => c.surface.marks.filter(m => m.length > 5).length), [48, 48, 6, 36]);
  for (const { surface } of charts) {
    assert.deepEqual(surface.ranges, ["North", "South"]);
    assert.deepEqual(surface.colors.slice(0, 2), ["147C97", "EC843D"]);
    assert.ok(surface.marks.every(([band, ...coords]) => surface.colors[band] && coords.every(n => n >= 0 && n <= 1)));
    assert.ok(surface.labels.some(label => label[2] === "Q4"));
  }
  assert.ok(charts[1].surface.labels.some(label => label[2] === "5"));
});

test("normalizes stacked areas per category independently of stacked lines", () => {
  const name = "ChartStacks.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.equal(chart.percentAxis, true);
  assert.deepEqual(chart.series[1].v, [6, 1, 0, 1]);
  assert.deepEqual(chart.series[1].spans, [[0.25, 1], [0.75, 1], [0, 0], [0.5, 1]]);
  assert.deepEqual(chart.series[3].spans, [[0.5, 1], [0.25, 0.5], [0.75, 1], [0, 0.25]]);
});

test("keeps negative stacks independent of a secondary value axis", () => {
  const name = "SecondaryAxis.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.deepEqual(chart.yTicks, [-5, -2.5, 0, 2.5, 5]);
  assert.deepEqual(chart.secondaryTicks, [100, 75, 50, 25, 0]);
  assert.deepEqual(chart.series[1].spans, [[0.3, 0], [0.9, 1]]);
  assert.deepEqual(chart.series[2].spans, [[1, 0.75], [1, 0.25]]);
});

test("flows a linked Word story through both right-to-left columns after editing", () => {
  const name = "BoxColumns.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  blocks[0].r[0].t = "Edited";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  const [first, last] = render().blocks[1].r.map(r => r.shape);
  assert.equal(first.textColumns, 2);
  assert.equal(first.rtlColumns, true);
  assert.equal(first.columnGap, 11.6);
  assert.deepEqual(last.previousBoxes.map(pair => pair.map(n => Math.round(10 * n))), [[920, 448], [920, 448]]);
});

test("aligns reversed categories, labels, curves and error bars through editing", () => {
  for (const name of ["ReversedBars.docx", "OnTicks.docx"]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    blocks[0].r[0].t = "Edited";
    call("edit", { blocks });
    call("open", { name }, call("save", { keep: true }).payload);
    const chart = render().blocks[1].r[0].chart;
    assert.equal(chart.reversedCategories, true);
    assert.deepEqual(chart.cats, ["North", "East", "South", "West", "Central"]);
    const first = chart.series[0];
    assert.equal(first.segments[0][0], chart.labels[0][1]);
    if (name === "ReversedBars.docx") {
      assert.equal(first.barWidth, 0.25);
      assert.deepEqual(chart.series.map(s => s.barOffset), [-0.1875, 0.1875]);
      assert.equal(chart.labels[0][1], 0.9375);
    } else {
      assert.equal(chart.categoriesOnTicks, true);
      assert.equal(chart.categoryLabelInterval, 2);
      assert.deepEqual(first.linePath.map(v => v.at(-2)), [1, 0.75, 0.5, 0.25, 0]);
    }
  }
});

test("keeps cached chart headings separate from rich primary and secondary axis titles", () => {
  for (const name of ["AxisTitles.docx", "AxisUnits.docx"]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    blocks[0].r[0].t = "Edited";
    call("edit", { blocks });
    call("open", { name }, call("save", { keep: true }).payload);
    const chart = render().blocks[1].r[0].chart;
    const titles = Object.fromEntries(chart.axisTitles.map(t => [t.edge, t]));
    const [x, y, w, h] = chart.axisFrame;
    assert.ok(titles.l.x < x && titles.b.y > y + h);
    assert.equal(titles.l.rotation, -90);
    if (name === "AxisTitles.docx") {
      assert.equal(chart.title, undefined);
      assert.equal(titles.b.text, "Quarter");
      assert.equal(titles.l.text, "Revenue (EUR)");
      assert.equal(titles.r.text, "Return (%)");
      assert.ok(titles.r.x > x + w && titles.r.bold);
    } else {
      assert.equal(chart.title, "Road test");
      assert.equal(titles.b.text, "Time (s)");
    }
  }
});

test("resolves picture markers within the chart after editing a Word file", () => {
  const name = "PictureMarkers.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  function markers() {
    const { symbol, symbols } = render().blocks[1].r[0].chart.series[0];
    assert.equal(symbols[2].picture, undefined);
    assert.equal(symbols[3].picture, undefined);
    const bytes = [symbol.picture, symbols[1].picture].map(id => {
      const { result, payload } = call("media", { id });
      assert.equal(result.mime, "image/png");
      return Buffer.from(payload).toString("base64");
    });
    assert.notEqual(bytes[0], bytes[1]);
    return bytes;
  }
  const original = markers();
  const { blocks } = render();
  blocks[0].r[0].t = "Changed";
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(markers(), original);
});

test("keeps smooth scatter extrema and line chart gaps after a Word edit", () => {
  for (const name of ["SmoothXY.docx", "SmoothGaps.docx"]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    blocks[0].r[0].t = "Edited";
    call("edit", { blocks });
    call("open", { name }, call("save", { keep: true }).payload);
    const s = render().blocks[1].r[0].chart.series[0];
    if (name === "SmoothXY.docx") {
      assert.equal(s.segments, undefined);
      assert.equal(s.linePath.length, 6);
      assert.equal(s.linePath[1][3], s.linePath[1][5]);
      assert.deepEqual(s.linePath.map(v => v.slice(-2)), s.markers.map(m => m.slice(1, 3)));
    } else {
      assert.deepEqual(s.missing, [2]);
      assert.deepEqual(s.linePath.map(v => v.length), [2, 6, 2, 6, 6]);
    }
  }
});

test("keeps line and scatter point shapes, hidden markers and outlines after saving", () => {
  for (const name of ["Symbols.docx", "PointStyles.docx"]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    blocks[0].r[0].t = "After";
    call("edit", { blocks });
    call("open", { name }, call("save", { keep: true }).payload);
    const s = render().blocks[1].r[0].chart.series[0];
    assert.equal(s.symbol.name, "diamond");
    assert.equal(s.symbols[1].fill, "DE4828");
    assert.equal(s.symbols[2].name, "none");
    assert.equal(s.symbols[3].hollow, true);
    assert.equal(s.symbols[3].stroke, 2);
    assert.equal(s.symbols[4].vertices.length, 24);
    if (name === "Symbols.docx") assert.equal(s.segments.length, 5);
  }
});

test("keeps independent major intervals on reversed and secondary axes", () => {
  for (const name of ["Intervals.docx", "LogIntervals.docx"]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const chart = render().blocks[1].r[0].chart;
    if (name === "Intervals.docx") {
      assert.deepEqual(chart.yTicks, [-6, -4, -2, 0, 2, 4, 6]);
      assert.deepEqual(chart.secondaryTicks, [90, 60, 30, 0]);
      assert.deepEqual(chart.secondaryTickPositions.map(p => Math.round(100 * p)), [10, 40, 70, 100]);
    } else {
      assert.deepEqual(chart.xTicks, [6, 3, 0]);
      assert.deepEqual(chart.xTickPositions, [0.25, 0.625, 1]);
      assert.deepEqual(chart.yTicks, [1, 10]);
    }
    const saved = call("save", { keep: true });
    call("open", { name }, saved.payload);
    assert.deepEqual(render().blocks[1].r[0].chart.yTickPositions, chart.yTickPositions);
  }
});

test("resolves reversed and logarithmic axes by ID and clips hidden points", () => {
  const name = "ChartAxes.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const chart = render().blocks[1].r[0].chart;
  assert.deepEqual(chart.xTicks, [8, 6, 4, 2, 0]);
  assert.deepEqual(chart.yTicks, [1, 10]);
  assert.ok(Math.abs(chart.yTickPositions[1] - Math.log(10) / Math.log(16)) < 1e-9);
  assert.deepEqual(chart.series[0].markers, [[2, 1, 0.25, 1], [3, 0.25, 0.5, 2 / 3]]);
});

test("preserves Pages chart types, titles and independent scales in Word", () => {
  const name = "Mixed.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/Mixed.pages", import.meta.url))));
  const check = () => {
    const charts = render().blocks.flatMap(b => b.r ?? []).map(r => r.chart).filter(Boolean);
    const dual = charts.find(c => c.title === "Sales & Rate");
    assert.deepEqual(dual.yTicks, [-2, 0, 2, 4, 6]);
    assert.deepEqual(dual.secondaryTicks, [0, 250, 500, 750, 1000]);
    assert.equal(dual.series[1].k, "line");
    const mixed = charts.find(c => c.title === "Mixed");
    assert.deepEqual(mixed.series.map(s => s.k ?? mixed.kind), ["column", "area", "line"]);
    const donut = charts.find(c => c.kind === "doughnut");
    assert.equal(donut.legend, undefined);
    assert.deepEqual(donut.radii, [0.5, 0.5 + 1 / 6, 0.5 + 1 / 3, 1]);
    assert.deepEqual(charts.find(c => c.kind === "radar").cats, ["A", "B", "C", "D"]);
  };
  check();
  call("open", { name: "Mixed.docx" }, call("save", { format: "docx", keep: true }).payload);
  check();
});

test("keeps Pages scatter gaps and independent bubble coordinates on Word export", () => {
  const name = "Plot.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/Plot.pages", import.meta.url))));
  const check = () => {
    const charts = render().blocks.flatMap(b => b.r ?? []).map(r => r.chart).filter(Boolean);
    const scatter = charts.find(c => c.kind === "scatter");
    const bubble = charts.find(c => c.kind === "bubble");
    assert.deepEqual(scatter.series[0].markers.map(m => m.slice(0, 2)), [[0, 0], [2, 1]]);
    assert.deepEqual(bubble.series[1].markers.map(m => m[1]), [0, 1]);
    assert.deepEqual(bubble.series[0].markers.map(m => m[3]), [Math.sqrt(0.2), Math.sqrt(0.4)]);
  };
  check();
  call("open", { name: "Plot.docx" }, call("save", { format: "docx", keep: true }).payload);
  check();
});

test("preserves sparse bubble positions and relative areas through a text edit", () => {
  const name = "Bubble.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks } = render();
    const chart = blocks[1].r[0].chart;
    assert.equal(chart.kind, "bubble");
    assert.deepEqual(chart.xTicks, [-2, 0, 2, 4, 6]);
    assert.deepEqual(chart.yTicks, [0, 2, 4, 6, 8]);
    assert.deepEqual(chart.series[0].markers, [[0, 0, 1, 1 / 3], [2, 0.25, 0.25, 1], [3, 1, 0.5, 2 / 3]]);
    if (pass) assert.equal(blocks[0].r[0].t, "After");
    else {
      blocks[0].r[0].t = "After";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("retains vertical writing across a section break and text edit", () => {
  const name = "VerticalSections.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, sections } = render();
    assert.deepEqual(sections.map(s => s.td), ["tbRl", undefined]);
    assert.equal(blocks[3].r[0].t, "Horizontal");
    if (pass) assert.equal(blocks[0].r[0].t, "編集後");
    else {
      blocks[0].r[0].t = "編集後";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("keeps Word reflection geometry and fading through text edits", () => {
  const name = "Reflection.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const { start, end, a, b, y, angle, sy, ax, ay } = runStyles[blocks[0].r[0].s].reflection;
    assert.deepEqual([start, end, a, b, y, angle, sy, ax, ay], [0, 1, 0.75, 0, 4, 90, -1, 0, 1]);
    if (pass) assert.equal(blocks[0].r[0].t, "Edited");
    else {
      blocks[0].r[0].t = "Edited";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("keeps independent stroke and fill gradients after text edits", () => {
  const name = "TextStrokes.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const [filled, hollow] = blocks.map(block => runStyles[block.r[0].s]);
    assert.deepEqual(filled.grad.stops, [[0, "FF0000", 1], [1, "0000FF", 1]]);
    assert.equal(filled.stroke.c, "00FF00");
    assert.equal(hollow.inkAlpha, 0);
    assert.deepEqual(hollow.stroke.grad.stops, [[0, "FF00FF", 1], [1, "00FFFF", 1]]);
    if (pass) assert.equal(blocks[1].r[0].t, "Edited");
    else {
      blocks[1].r[0].t = "Edited";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("retains Word gradient stops, translucent ink and an independent stroke", () => {
  const name = "TextFills.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const [gradient, outlined] = blocks.map(block => runStyles[block.r[0].s]);
    assert.deepEqual(gradient.grad.stops, [[0, "FF0000", 1], [1, "0000FF", 1]]);
    assert.deepEqual(gradient.grad.lin, [0, 0]);
    assert.equal(outlined.inkAlpha, 0.5);
    assert.deepEqual(outlined.stroke, { w: 1, c: "FF00FF", a: 1 });
    if (pass) assert.equal(blocks[0].r[0].t, "Edited");
    else {
      blocks[0].r[0].t = "Edited";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("keeps Word glow and shadow separate from the legacy shadow toggle", () => {
  const name = "TextEffects.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const [modern, legacy] = blocks[0].r.map(r => runStyles[r.s]);
    assert.deepEqual(modern.shadow, { x: 8, y: 0, b: 1, a: 0.8, c: "FF0000" });
    assert.deepEqual(modern.glow, { x: 0, y: 0, b: 5, a: 1, c: "0000FF" });
    assert.equal(modern.sh, undefined);
    assert.equal(legacy.sh, true);
    if (pass) assert.equal(blocks[0].r[0].t, "Edited");
    else {
      blocks[0].r[0].t = "Edited";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("keeps grouped fit widths and character scaling through text edits", () => {
  const name = "RunWidths.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    assert.deepEqual(blocks[0].r.map(r => [runStyles[r.s].fitId, runStyles[r.s].fitWidth]), [["12", 90], ["12", 90], ["13", 30]]);
    assert.deepEqual(blocks[1].r.map(r => runStyles[r.s].scaleX), [1.5, undefined]);
    if (pass) assert.equal(blocks[0].r[1].t, "Edited");
    else {
      blocks[0].r[1].t = "Edited";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("retains themed borders across adjacent runs and a text edit", () => {
  const name = "RunBorders.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const edges = blocks[0].r.map(r => runStyles[r.s].border);
    assert.equal(edges[0], undefined);
    assert.equal(edges[3], undefined);
    assert.deepEqual(edges[1], edges[2]);
    assert.deepEqual([edges[1].s, edges[1].w, edges[1].p, edges[1].c[0]], ["solid", 2, 2, "#ff0000"]);
    assert.equal(runStyles[blocks[1].r[0].s].border.s, "double");
    if (pass) assert.equal(blocks[0].r[2].t, "Edited");
    else {
      blocks[0].r[2].t = "Edited";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("resolves remapped theme colors and keeps independent text edits after reopening", () => {
  const name = "ThemeColors.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const paragraph = blocks[0];
    const looks = paragraph.r.map(run => runStyles[run.s]);
    assert.deepEqual(looks.map(look => look.c[0]), ["#ff7f7f", "#123456", "#abcdef", pass ? "#005599" : "#0000ff"]);
    assert.equal(looks[0].uc[0], "#000080");
    assert.equal(paragraph.s.bg[0], "#ccccff");
    if (!pass) {
      paragraph.r[0].p = { b: true };
      paragraph.r[3].p = { c: "005599" };
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    } else assert.equal(looks[0].b, true);
  }
});

test("inherits Word typography and keeps disabled OpenType features across a text edit", () => {
  const name = "OpenType.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks, runStyles } = render();
    const [first, second] = blocks[0].r.map(r => runStyles[r.s]);
    assert.deepEqual(first.features, { liga: true, clig: true, dlig: true, hlig: false,
      onum: true, lnum: false, tnum: false, pnum: true, ss02: true, ss20: true });
    assert.deepEqual(second.features, { liga: false, clig: false, dlig: false, hlig: false,
      onum: false, lnum: true, tnum: true, pnum: false, ss02: false, ss20: true, calt: false });
    assert.equal(first.kern, true);
    assert.equal(second.kern, false);
    if (pass) assert.equal(blocks[0].r[1].t, "Updated 789");
    else {
      blocks[0].r[1].t = "Updated 789";
      call("edit", { blocks });
      call("open", { name }, call("save", { keep: true }).payload);
    }
  }
});

test("carries the marker alignment, suffix and formatting independently of the text", () => {
  const name = "ListPlacement.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks, runStyles } = render();
  assert.deepEqual(blocks.map(p => p.s.labelAlign), ["right", "center", "left"]);
  assert.deepEqual(blocks.map(p => p.s.suffix), ["tab", "nothing", "space"]);
  for (const p of blocks) {
    assert.equal(p.l, "10.");
    assert.equal(runStyles[p.ls].z, 15);
    assert.ok(runStyles[p.ls].b);
    assert.notEqual(p.ls, p.r[0].s);
  }
});

test("reads picture bullets from numbering relationships and falls back on a missing override", () => {
  const name = "PictureBullets.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const blocks = render().blocks;
    assert.deepEqual(blocks.map(p => p.l), ["•", "•", "•"]);
    const { id, w, h } = blocks[0].bullet;
    assert.deepEqual([w, h], [12, 9]);
    assert.equal(blocks[1].bullet, undefined);
    assert.deepEqual(blocks[2].bullet, blocks[0].bullet);
    assert.equal(call("media", { id }).result.mime, "image/png");
    if (!pass) call("open", { name }, call("save", { keep: true }).payload);
  }
});

test("synchronizes pictures and localized choices through shared custom XML", () => {
  const name = "MappedControls.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const fields = () => call("info").result.forms;
  const fill = (index, value) => call("fillForm", { id: fields()[index].id, value });
  const reopen = () => call("open", { name }, call("save", { keep: true }).payload);
  const ids = () => render().blocks.slice(0, 4).map(block => (block.picture ?? block.r[0]).id);
  const photo = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC";
  const colors = () => fields().slice(4, 7).map(field => field.value);
  fill(0, photo);
  const [newId] = ids();
  assert.notEqual(newId, "rId2");
  assert.deepEqual(ids(), [newId, newId, "rId2", "rId2"]);
  call("undo");
  assert.deepEqual(ids(), Array(4).fill("rId2"));
  call("redo");
  fill(5, "Blue");
  assert.deepEqual(colors(), ["B", "Blue", "Bleu"]);
  reopen();
  assert.deepEqual(colors(), ["B", "Blue", "Bleu"]);
  assert.deepEqual(ids(), [newId, newId, "rId2", "rId2"]);
  assert.equal(Buffer.from(call("media", { id: newId }).payload).toString("base64"), photo);
  assert.equal(engine.call({ cmd: "fillForm", id: fields()[4].id, value: "invalid" }).response.ok, false);
  assert.deepEqual(colors(), ["B", "Blue", "Bleu"]);
  fill(4, "R");
  reopen();
  assert.deepEqual(colors(), ["R", "Red", "Rouge"]);
});

test("replaces individual pictures in a protected form without changing shared media", () => {
  const name = "PictureForm.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const value = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC";
  const fields = () => call("info").result.forms.filter(field => field.kind === "picture");
  const pictures = () => render().blocks.map(block => block.picture ?? block.r[0]);
  const ids = () => pictures().map(image => image.id);
  assert.deepEqual(fields().map(field => field.locked), [false, false, true, true]);
  for (const { id } of fields().slice(2)) {
    assert.equal(engine.call({ cmd: "fillForm", id, value }).response.ok, false);
  }
  assert.equal(engine.call({ cmd: "fillForm", id: fields()[0].id, value: "AAAA" }).response.ok, false);
  const before = ids();
  assert.deepEqual(before, Array(4).fill("rId2"));
  call("fillForm", { id: fields()[0].id, value });
  const first = ids()[0];
  assert.notEqual(first, "rId2");
  call("undo");
  assert.deepEqual(ids(), before);
  call("redo");
  call("fillForm", { id: fields()[1].id, value });
  const logo = ids()[1];
  assert.notEqual(logo, first);
  assert.notEqual(logo, "rId2");
  assert.equal(call("open", { name }, call("save", { keep: true }).payload).result.allowsTyping, false);
  assert.deepEqual(ids(), [first, logo, "rId2", "rId2"]);
  const bytes = id => Buffer.from(call("media", { id }).payload).toString("base64");
  assert.equal(bytes(first), value);
  assert.equal(bytes(logo), value);
  assert.notEqual(bytes("rId2"), value);
  for (const image of pictures()) assert.deepEqual([image.w, image.h, image.alt], [72, 36, "Portrait"]);
});

test("resets answers in new table rows and preserves the original protected form", () => {
  const name = "RepeatingRows.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const fields = () => call("info").result.forms.filter(field => !field.id.startsWith("property/"));
  const values = () => fields().map(f => f.value);
  const fill = (index, value) => call("fillForm", { id: fields()[index].id, value });
  const reopen = () => call("open", { name }, call("save", { keep: true }).payload);
  const original = ["Ada", "1", "2026-10-02", "Author"];
  assert.deepEqual(values(), ["1", ...original]);
  fill(0, "2");
  assert.deepEqual(values(), ["2", ...original, "", "0", "", ""]);
  const grid = () => render().blocks[0].table.rows;
  assert.deepEqual(grid().map(row => row.c.length), [4, 4]);
  assert.equal(grid()[1].c[1].b[0].r[0].t, "□");
  call("undo");
  assert.deepEqual(values(), ["1", ...original]);
  call("redo");
  fill(5, "Jo");
  fill(7, "2028-02-29");
  fill(8, "Reader");
  assert.equal(reopen().result.allowsTyping, false);
  assert.deepEqual(values(), ["2", ...original, "Jo", "0", "2028-02-29", "Reader"]);
  assert.equal(grid()[1].c[0].b[0].r[0].t, "Jo");
  fill(0, "1");
  reopen();
  assert.deepEqual(values(), ["1", ...original]);
});

test("adds, edits and removes a repeating form item across undo and reopen", () => {
  const name = "Repeating.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const fields = () => call("info").result.forms.filter(field => !field.id.startsWith("property/"));
  const values = () => fields().map(f => f.value);
  const fill = (index, value) => call("fillForm", { id: fields()[index].id, value });
  assert.deepEqual(values(), ["1", "Ada"]);
  fill(0, "2");
  assert.deepEqual(values(), ["2", "Ada", ""]);
  fill(2, "Jo & Li");
  call("undo");
  assert.deepEqual(values(), ["2", "Ada", ""]);
  call("redo");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(values(), ["2", "Ada", "Jo & Li"]);
  fill(0, "1");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(values(), ["1", "Ada"]);
});

test("edits Word metadata and preserves it when saving with a reviewer name", () => {
  const name = "Metadata.docx";
  call("new", { name });
  call("fillForm", { id: "property/TITLE", value: "Café & Tea" });
  call("fillForm", { id: "property/COMPANY", value: "Example" });
  const saved = call("save", { author: "Ada" }).payload;
  const { properties } = call("open", { name }, saved).result;
  assert.equal(properties.TITLE, "Café & Tea");
  assert.equal(properties.COMPANY, "Example");
  assert.equal(properties.LASTSAVEDBY, "Ada");
});

test("edits custom properties in their related part and refreshes DOCPROPERTY fields", () => {
  const name = "Properties.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const fields = () => call("info").result.forms.filter(f => f.id.startsWith("property/custom/"));
  assert.deepEqual(fields().map(f => f.title), ["Project Name", "Count", "Reviewed"]);
  const values = ["Café & Tea", "-12", "1"];
  fields().forEach((field, i) => call("fillForm", { id: field.id, value: values[i] }));
  call("undo");
  assert.equal(fields()[2].value, "0");
  call("redo");
  call("updateFields", { count: 1 });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(fields().map(f => f.value), values);
  assert.deepEqual(texts(), ["Café & Tea", "-12", "true"]);
});

test("edits custom dates while retaining time, fractions and offset", () => {
  const name = "PropertyDates.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const field = title => call("info").result.forms.find(f => f.title === title);
  assert.equal(field("Deadline").kind, "date");
  assert.equal(field("Deadline").value, "2024-03-01");
  assert.equal(field("Start").kind, "date");
  assert.equal(field("Invalid").locked, true);
  call("fillForm", { id: field("Deadline").id, value: "2028-02-29" });
  call("undo");
  assert.equal(field("Deadline").value, "2024-03-01");
  call("redo");
  call("fillForm", { id: field("Start").id, value: "2027-12-31" });
  call("updateFields", { count: 1 });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(field("Deadline").value, "2028-02-29");
  assert.deepEqual(texts(), ["2028-02-29T23:58:17.1234567-07:00", "2028-02-29 23:58:17", "2027-12-31T02:00:00Z"]);
});

test("omits spacing only between adjacent paragraphs of the same style within a block list", () => {
  const name = "ContextSpacing.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const { blocks } = render();
  const spacing = p => [p.s.sb, p.s.sa];
  assert.deepEqual(blocks.slice(0, 2).map(spacing), [[12, 0], [0, 18]]);
  assert.deepEqual(blocks[2].rows[0].c[0].b.map(spacing), [[12, 0], [0, 18]]);
  assert.deepEqual(blocks.slice(3).map(spacing), [[12, 18], [0, 18]]);
});

test("resolves automatic paragraph spacing and hyphenation overrides", () => {
  const name = "Spacing.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [first, second] = render().blocks;
  assert.deepEqual([first.s.sb, first.s.sa, second.s.sb], [5, 10, 0]);
  assert.deepEqual([first.s.hyphens, first.s.hz, first.s.hl, first.s.noCaps], [true, 15, 2, true]);
  assert.equal(second.s.hyphens, undefined);
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(render().blocks[0].s.sa, 10);
});

test("follows links to hidden Word bookmarks without exposing them in the inspector", () => {
  const name = "Targets.docx";
  call("new", { name });
  const id = render().blocks[0].id;
  call("edit", { blocks: [{ k: "p", id, r: [{ t: "Jump 🌐 here" }] }] });
  const at = (o) => ({ p: id, o });
  call("bookmark", { op: "add", name: "_Ref42", a: at(8), f: at(12) });
  call("link", { a: at(0), f: at(4), address: "#_ref42" });
  const info = call("open", { name }, call("save", { keep: true }).payload).result;
  assert.deepEqual(info.bookmarks, []);
  const p = render().blocks[0];
  assert.equal(p.r[0].href, "#_ref42");
  assert.deepEqual(call("bookmarkTarget", { name: "_ref42" }).result, { name: "_Ref42", p: p.id, o: 8 });
  assert.deepEqual(call("bookmarkTarget", { name: "missing" }).result, {});
});

test("anchors bookmarks at selections and carets across edits and reopen", () => {
  const name = "Bookmarks.docx";
  call("new", { name });
  const id = render().blocks[0].id;
  call("edit", { blocks: [{ k: "p", id, r: [{ t: "ABCDEF" }] }] });
  const at = (o) => ({ p: id, o });
  call("bookmark", { op: "add", name: "Place", a: at(4), f: at(1) });
  call("bookmark", { op: "add", name: "Point", a: at(6), f: at(6) });
  call("bookmark", { op: "rename", name: "Place", value: "Here" });
  assert.equal(engine.call({ cmd: "bookmark", op: "rename", name: "Here", value: "Point" }).response.ok, false);
  const info = call("open", { name }, call("save", { keep: true }).payload).result;
  assert.deepEqual(info.bookmarks.map(({ name, o }) => [name, o]), [["Here", 1], ["Point", 6]]);
  call("bookmark", { op: "delete", name: "Here" });
  assert.equal(call("info").result.bookmarks.length, 1);
  call("undo");
  assert.equal(call("info").result.bookmarks.length, 2);
  assert.deepEqual(texts(), ["ABCDEF"]);
  call("bookmark", { op: "reference", name: "Here", a: { p: render().blocks[0].id, o: 6 } });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(texts(), ["ABCDEFBCD"]);
});

test("resolves a tracked grid independently and undoes it", () => {
  const name = "Revisions.docx";
  const input = new Uint8Array(readFileSync(new URL(name, import.meta.url)));
  const info = call("open", { name }, input).result;
  assert.equal(info.structure.length, 5);
  const grid = info.structure.find((item) => item.id.startsWith("grid/"));
  call("structure", { id: grid.id, accept: false });
  assert.equal(call("info").result.structure.length, 4);
  call("undo");
  assert.equal(call("info").result.structure.length, 5);
  call("redo");
  call("revisions", { accept: true });
  const saved = call("open", { name }, call("save", { keep: true }).payload).result;
  assert.equal(saved.hasRevisions, false);
  assert.deepEqual(saved.structure, []);
});

test("updates Word fields using host pagination, file name and document content", () => {
  const name = "Fields.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const id = render().blocks[0].id;
  call("updateFields", { count: 6, pages: { [id]: 4 } });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(texts(), ["Chapter one", "Chapter one", "4", name, "6", "3.14", "Yes"]);
});

test("refreshes multiple tables of contents without changing locked lists or switches", () => {
  const name = "Contents.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  function refresh() {
    const [north, south] = render().blocks.slice(-2);
    call("updateFields", { count: 6, pages: { [north.id]: 3, [south.id]: 6 } });
  }
  const rows = () => render().blocks.slice(0, 4).map(block =>
    block.r.map(run => run.k === "tab" ? "\t" : run.t ?? "").join(""));
  refresh();
  const expected = ["Figure 1 North\t3", "Figure 2 South\t6", "Chapter", "Cached"];
  assert.deepEqual(rows(), expected);
  call("undo");
  assert.equal(rows()[0], "Cached");
  call("redo");
  call("open", { name }, call("save", { keep: true }).payload);
  refresh();
  assert.deepEqual(rows(), expected);
});

test("refreshes a sorted Word index with cross-references and page numbers", () => {
  const name = "Index.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [, first, second] = render().blocks;
  call("updateFields", { count: 6, pages: { [first.id]: 2, [second.id]: 6 } });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(texts().slice(0, 2), ["Apple - See Fruit", "Zinc - 2, 6"]);
});

test("exposes Word hyperlink field targets without replacing the display text", () => {
  const name = "FieldLinks.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const links = () => render().blocks[0].r.map(run => [run.t, run.href]);
  const expected = [["Open", "https://example.org/path?a=1&b=2#Here"], ["Go", "#Chapter"]];
  assert.deepEqual(links(), expected);
  call("updateFields", { count: 1 });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(links(), expected);
});

test("updates nested field instructions and displays only the outer result", () => {
  const name = "Nested.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const refresh = page => call("updateFields", { count: 8, pages: { [render().blocks[0].id]: page } });
  assert.deepEqual(texts(), ["Cached"]);
  refresh(2);
  assert.deepEqual(texts(), ["Page two"]);
  call("undo");
  assert.deepEqual(texts(), ["Cached"]);
  call("redo");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(texts(), ["Page two"]);
  refresh(3);
  assert.deepEqual(texts(), ["Other"]);
});

test("restarts note references by page and preserves them through a paragraph edit", () => {
  const name = "Notes.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const doc = render();
  assert.deepEqual(doc.blocks.map(block => doc.notes[block.r[1].noteKey]), ["Source 1", "Source 2", "Source 3"]);
  const marks = doc.blocks.map((block, i) => ({
    textContent: block.r[1].t, dataset: { noteGroup: block.r[1].group },
    getBoundingClientRect: () => ({ top: [50, 80, 1250][i] * 1.5 }),
  }));
  const view = { doc, zoom: 1.5, flow: { querySelectorAll: () => marks }, column: { getBoundingClientRect: () => ({ top: 0 }) } };
  assert.equal(PageEditor.prototype.renumberNotes.call(view, [{ top: 0 }, { top: 1200 }]), true);
  assert.deepEqual(marks.map(mark => mark.textContent), ["IV", "V", "IV"]);
  const blocks = doc.blocks.map(({ id }) => ({ id }));
  blocks[2] = { k: "p", id: blocks[2].id, r: [{ t: "Revised" }, { k: "tok", r: doc.blocks[2].r[1].r, t: "IV" }] };
  call("edit", { blocks });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(render().blocks[2].r[1].note, true);
  assert.equal(render().notes[render().blocks[2].r[1].noteKey], "Source 3");
});

test("exposes running heading references without replacing the Word field", () => {
  const name = "Chapters.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const header = render().sections[0].head.default;
  assert.equal(header.t, "Chapter - {STYLEREF_0}");
  assert.equal(header.refs[0].style, "Heading1");
  call("open", { name }, call("save", { keep: true }).payload);
  const reopened = render().sections[0].head.default;
  const content = (part) => ({ ...part, blocks: part.blocks.map(({ id, ...block }) => block) });
  assert.deepEqual(content(reopened), content(header));
  assert.ok(reopened.blocks[0].r.some((run) => run.t === "{STYLEREF_0}"));
});

test("renders the header logo from its own part and retains footer table fields", () => {
  const name = "header.docx";
  const fixture = new URL("../../../Apple/LibrettoTests/Resources/Rendering/" + name, import.meta.url);
  call("open", { name }, new Uint8Array(readFileSync(fixture)));
  for (let pass = 0; pass < 2; pass++) {
    if (pass) call("open", { name }, call("save", { keep: true }).payload);
    const doc = render();
    const { head, foot } = doc.sections[0];
    const [logo, tab, title] = head.default.blocks[0].r;
    assert.equal(call("media", { id: logo.id }).result.mime, "image/png");
    assert.equal(tab.k, "tab");
    assert.equal(doc.runStyles[title.s].b, true);
    assert.equal(head.default.watermark.text, "DRAFT");
    const cells = foot.default.blocks[0].rows[0].c;
    assert.match(JSON.stringify(cells), /\{PAGE\}/);
    assert.match(JSON.stringify(cells), /\{NUMPAGES\}/);
  }
});

test("edits formatted margin text without changing the live fields or logo", () => {
  const name = "header.docx";
  const fixture = new URL("../../../Apple/LibrettoTests/Resources/Rendering/" + name, import.meta.url);
  call("open", { name }, new Uint8Array(readFileSync(fixture)));
  const fields = () => call("info").result.forms.filter(field => field.id.startsWith("margin/"));
  const title = fields().find(field => field.value === "Quarterly Report");
  const cell = fields().find(field => field.value === "Confidential");
  assert.ok(!fields().some(field => field.value === "1"));
  call("fillForm", { id: title.id, value: "Spring & Summer" });
  call("undo");
  assert.equal(fields().find(field => field.id === title.id).value, title.value);
  call("redo");
  call("fillForm", { id: cell.id, value: "Private" });
  call("open", { name }, call("save", { keep: true }).payload);
  const doc = render();
  const { head, foot } = doc.sections[0];
  const [logo, , changed] = head.default.blocks[0].r;
  assert.equal(call("media", { id: logo.id }).result.mime, "image/png");
  assert.equal(changed.t, "Spring & Summer");
  assert.equal(doc.runStyles[changed.s].b, true);
  assert.equal(head.default.watermark.text, "DRAFT");
  assert.equal(foot.default.blocks[0].k, "t");
  assert.equal(foot.default.t, "PrivatePage {PAGE} of {NUMPAGES}");
});

test("retains rotated headings and first-page borders across a save", () => {
  const name = "PageLayout.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const check = () => {
    const doc = render();
    const rows = doc.blocks[0].rows;
    assert.equal(rows[1].hx, 105);
    for (const row of rows) assert.deepEqual(row.c.map(cell => cell.dir), ["down", "up", undefined]);
    assert.equal(doc.blocks.at(-1).mi, true);
    assert.equal(doc.sections[0].mirror, true);
    assert.equal(doc.sections[0].ml, 90);
    assert.equal(doc.sections[0].mr, 54);
    assert.deepEqual(doc.sections[0].ln, { by: 2, start: 10, distance: 18, restart: "newPage" });
    assert.equal(doc.blocks[1].sln, true);
    const border = doc.sections[0].pb;
    assert.equal(border.d, "firstPage");
    assert.equal(border.fp, true);
    assert.equal(border.s.t.st, "double");
    assert.equal(border.s.b.sp, 24);
  };
  check();
  call("open", { name }, call("save", { keep: true }).payload);
  check();
  call("pageSetup", { gutter: 24 });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(call("info").result.pageSetup.gutter, 24);
  assert.equal(render().sections[0].ml, 96);
  assert.equal(render().sections[0].mr, 54);
});

test("keeps the vertical alignment of each section", () => {
  const name = "Alignment.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const modes = () => render().sections.map(section => section.va ?? "top");
  assert.deepEqual(modes(), ["center", "bottom", "top", "both"]);
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(modes(), ["center", "bottom", "top", "both"]);
  call("pageSetup", { vertical: "center" });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(modes(), ["center", "bottom", "top", "center"]);
});

test("retains both Word picture sources and skips unreadable SVG extensions", () => {
  const name = "Vector.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const pictures = () => render().blocks.flatMap(block => block.r ?? []).filter(run => run.k === "img");
  assert.deepEqual(pictures().map(p => p.svg), ["Vector", undefined, undefined]);
  const field = call("info").result.forms.find(field => field.id.endsWith("/alt"));
  call("fillForm", { id: field.id, value: "Vector shape" });
  call("open", { name }, call("save", { keep: true }).payload);
  const [first, gray, red] = pictures();
  assert.equal(first.alt, "Vector shape");
  assert.equal(first.matrix, undefined);
  assert.deepEqual(gray.matrix.slice(0, 5), [0.1063, 0.3576, 0.0361, 0, 0.35]);
  assert.equal(gray.matrix[18], 0.5);
  assert.deepEqual(red.matrix.slice(0, 5), [0, 0, 0, 0, 1]);
  assert.equal(red.softEdge, 2);
  assert.equal(red.frameStyle.line, "00FF00");
  assert.equal(red.frameStyle.lw, 3);
  assert.deepEqual(red.frameStyle.shadow, { b: 2, x: 10, y: 0, c: "0000FF", a: 1, t: false });
  assert.equal(call("media", { id: first.svg }).result.mime, "image/svg+xml");
  assert.equal(call("media", { id: first.id }).result.mime, "image/png");
});

test("distinguishes automatic and fixed tables with a percentage cell width", () => {
  const name = "AutoColumns.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const [automatic, fixed] = render().blocks;
  assert.equal(automatic.autoFit, true);
  assert.equal(fixed.autoFit, false);
  assert.deepEqual(fixed.w, [60, 180]);
  assert.deepEqual(automatic.w, fixed.w);
});

test("groups rows joined by a vertical merge after reopening", () => {
  const name = "MergedRows.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const { rows } = render().blocks[0];
  assert.deepEqual(rows.map(row => row.keepRows ?? 1), [1, 1, 1, 1, 3, 1, 1, 1, 1, 1, 1, 1]);
  assert.equal(rows[4].c[0].rowSpan, 3);
  assert.equal(rows[4].c[0].va, "bottom");
  assert.deepEqual(rows[6].c[0].bg, rows[4].c[0].bg);
  assert.deepEqual(rows.slice(4, 7).map(row => row.c[0].vm), ["r", "c", "c"]);
});

test("resolves percentage table widths against the section column", () => {
  const name = "ColumnTable.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const table = render().blocks[0];
  assert.deepEqual(table.w, [72, 36]);
  assert.equal(table.rows.length, 12);
});

test("keeps right-to-left column frames and breaks on reopen", () => {
  const name = "RTLColumns.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const { sections, blocks } = render();
  assert.equal(sections[0].rtl, true);
  assert.deepEqual(sections[0].columns, [{ x: 252, w: 216 }, { x: 0, w: 216 }]);
  assert.equal(blocks[0].r[1].k, "col");
  assert.equal(blocks[1].r.at(-1).k, "col");
});

test("mirrors table edges without reordering stored cells", () => {
  const name = "VisualOrder.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const [rtl, ltr] = render().blocks;
  assert.equal(rtl.rtl, true);
  assert.equal(rtl.a, "right");
  assert.equal(rtl.in, 18);
  assert.equal(rtl.rows[0].c[0].span, 2);
  assert.equal(rtl.rows[0].c[0].bd.r.w, 2);
  assert.equal(rtl.rows[0].c[0].pad[1], 18);
  assert.equal(ltr.rtl, undefined);
  assert.equal(ltr.rows[0].c[0].bd.l.w, 2);
});

test("keeps independent complex script sizes and emphasis when editing a mixed run", () => {
  const name = "ScriptSizes.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [first, second] = render().blocks;
  const runs = first.r.map(({ r, t }) => ({ r, t: t === "Start" ? "Begin" : t }));
  call("edit", { blocks: [{ k: "p", id: first.id, r: runs }, { id: second.id }] });
  call("open", { name }, call("save", { keep: true }).payload);
  const { blocks, runStyles } = render();
  const parts = blocks.flatMap(p => p.r);
  assert.deepEqual(parts.map(p => p.t), ["Begin", "שלום", "End", "ABC", "مَرْحَبًا"]);
  assert.deepEqual(parts.map(p => runStyles[p.s].z), [11, 20, 11, 11, 16]);
  assert.deepEqual(parts.map(p => !!runStyles[p.s].b), [true, false, true, false, true]);
  assert.deepEqual(parts.map(p => !!runStyles[p.s].i), [false, true, false, false, false]);
  assert.equal(parts[0].r, parts[2].r);
});

test("selects script fonts while keeping one editable Word run", () => {
  const name = "ScriptFonts.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [first, ...others] = render().blocks;
  const runs = first.r.map(({ r, t }) => ({ r, t: t === "Hello" ? "Welcome" : t }));
  call("edit", { blocks: [{ k: "p", id: first.id, r: runs }, ...others.map(({ id }) => ({ id }))] });
  call("open", { name }, call("save", { keep: true }).payload);
  const { blocks, runStyles } = render();
  const parts = blocks[0].r;
  assert.deepEqual(parts.map(p => p.t), ["Welcome", "مَرْحَبًا", "世界"]);
  assert.equal(new Set(parts.map(p => p.r)).size, 1);
  assert.ok(parts.every(p => runStyles[p.s].b));
  assert.ok(runStyles[parts[1].s].f.startsWith('"MissingArabic575", "Arial"'));
  assert.ok(runStyles[parts[2].s].f.startsWith('"MS Mincho"'));
  assert.equal(blocks[1].r[0].s, parts[1].s);
  assert.ok(!runStyles.some(style => style.f?.includes("Unused575")));
});

test("uses the document font table after reopening without changing the requested faces", () => {
  const name = "FontTable.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const { blocks, runStyles } = render();
  const faces = blocks.map(p => runStyles[p.r[0].s].f);
  assert.ok(faces[0].startsWith('"MissingBook575", "Times New Roman"'));
  assert.ok(faces[1].startsWith('"MissingCode575", "Courier New", "Courier", "Liberation Mono"'));
  assert.ok(faces[2].startsWith('"MissingSerif575", "Times New Roman"') && faces[2].endsWith("serif"));
  assert.ok(faces[3].startsWith('"Times", "Times New Roman"'));
});

test("fits overwide tables to the paper and keeps negative indents on save", () => {
  const name = "WideTables.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const tables = render().blocks.filter(block => block.k === "t");
  assert.deepEqual(tables.map(table => [table.pageX, table.w[0]]), [[-32, 336], [-40, 360], [-40, 320], [undefined, 280]]);
});

test("keeps only the original heading rows when saving a multipage table", () => {
  const name = "RepeatRows.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { rows } = render().blocks[0];
    assert.equal(rows.length, 14);
    assert.deepEqual(rows.filter(row => row.hd).map(row => row.c[0].b[0].r[0].t), ["Item 1", "Item 2"]);
    if (!pass) call("open", { name }, call("save", { keep: true }).payload);
  }
});

test("round trips Word row splitting without splitting the stored cells", () => {
  for (const [name, keep] of [["FlowRows.docx", false], ["KeepRows.docx", true]]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    call("open", { name }, call("save", { keep: true }).payload);
    const { rows } = render().blocks[0];
    assert.deepEqual(rows.map(row => !!row.cantSplit), [keep, keep, keep]);
    assert.deepEqual(rows.flatMap(row => row.c[0].b.map(p => p.r[0].t)),
      Array.from({ length: 18 }, (_, i) => "Item " + (i + 1)));
  }
});

test("keeps explicit cell paragraph spacing without padding cells with body defaults", () => {
  for (const [file, before, after] of [
    ["CellParagraphSpacing.docx", 4, 12],
    ["../../../Apple/LibrettoTests/Resources/Rendering/table.docx", 0, 0],
  ]) {
    call("open", { name: basename(file) }, new Uint8Array(readFileSync(new URL(file, import.meta.url))));
    const table = render().blocks.find(b => b.rows);
    const style = table.rows[0].c[0].b[0].s;
    assert.deepEqual([style.sb, style.sa], [before, after]);
  }
});

test("keeps spaced cell borders independent and honors zero row spacing", () => {
  const name = "CellSpacing.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const rows = render().blocks[0].rows;
  assert.deepEqual(rows.map(row => row.gap ?? 0), [6, 0, 6]);
  assert.deepEqual(rows.map(row => row.c[0].bd.r.w), [1, 3, 1]);
  assert.equal(rows[0].c[1].bd.l.w, 3);
});

test("edits row splitting over a reversed selection and retains it across undo and save", () => {
  const name = "FlowRows.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [first, second] = render().blocks[0].rows.map(row => row.c[0].id);
  const flags = () => render().blocks[0].rows.map(row => !!row.cantSplit);
  call("table", { cell: second, endCell: first, op: "rowKeep" });
  assert.deepEqual(flags(), [true, true, false]);
  call("undo");
  assert.deepEqual(flags(), [false, false, false]);
  call("redo");
  call("table", { cell: second, op: "rowSplit" });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(flags(), [true, false, false]);
});

test("changes selected row heights and table alignment across a save", () => {
  const name = "FitCells.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [first, second, third] = render().blocks[0].rows.map(row => row.c[0].id);
  call("table", { cell: first, op: "tableRight" });
  call("table", { cell: second, endCell: third, op: "row24" });
  call("table", { cell: first, op: "rowMinimum" });
  call("table", { cell: third, op: "rowAuto" });
  call("open", { name }, call("save", { keep: true }).payload);
  const table = render().blocks[0];
  assert.equal(table.a, "right");
  assert.equal(table.rows[0].h, 24);
  assert.equal(table.rows[1].hx, 24);
  assert.equal(table.rows[2].hx, undefined);
});

test("formats a reversed range of cells, undoes and saves only the selected rows", () => {
  const name = "FitCells.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const cells = () => render().blocks[0].rows.map(row => row.c[0]);
  const [first, second] = cells();
  const format = op => call("table", { cell: second.id, endCell: first.id, op });
  format("alignCenter");
  call("undo");
  assert.equal(cells()[0].va, "top");
  call("redo");
  format("margin6");
  format("borderDouble");
  format("wrap");
  call("open", { name }, call("save", { keep: true }).payload);
  const saved = cells();
  assert.equal(saved[2].va, "top");
  for (const cell of saved.slice(0, 2)) {
    assert.equal(cell.va, "center");
    assert.deepEqual(cell.pad, [6, 6, 6, 6]);
    assert.equal(cell.bd.l.s, "double");
    assert.ok(!cell.fit && !cell.nowrap);
  }
});

test("preserves fit text, no wrap and explicit off settings in table cells", () => {
  const name = "FitCells.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("open", { name }, call("save", { keep: true }).payload);
  const cells = render().blocks[0].rows.map(row => row.c[0]);
  assert.deepEqual(cells.map(cell => [!!cell.fit, !!cell.nowrap]), [[true, false], [false, true], [false, false]]);
});

test("round-trips pasted paragraph border styles and padding", () => {
  const name = "Shading.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [p] = render().blocks;
  const borders = Object.fromEntries(["double", "dotted", "dashed", "solid"].map((s, i) =>
    ["trbl"[i], { w: 2, c: "123456", p: i + 1, s }]));
  call("paragraph", { a: { p: p.id, o: 0 }, set: { borders } });
  call("open", { name }, call("save", { keep: true }).payload);
  const edges = render().blocks[0].s.bd;
  for (const [key, edge] of Object.entries(borders)) {
    assert.equal(edges[key].s, edge.s);
    assert.equal(edges[key].p, edge.p);
    assert.equal(edges[key].w, edge.w);
    assert.equal(edges[key].c[0], "#123456");
  }
});

test("keeps cell stripes when changing paragraph shading to a solid color", () => {
  const name = "Shading.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const [p, table] = render().blocks;
  assert.equal(p.s.pattern.cells.split("1").length - 1, 13);
  const stripes = table.rows[0].c[0].pattern;
  assert.equal(stripes.cells, "11001100".repeat(8));
  assert.equal(stripes.fg[0], "#0000ff");
  call("paragraph", { a: { p: p.id, o: 0 }, set: { shading: "#FFCCCC" } });
  call("open", { name }, call("save", { keep: true }).payload);
  const [updated, retained] = render().blocks;
  assert.equal(updated.s.pattern, undefined);
  assert.equal(updated.s.bg[0], "#ffcccc");
  assert.deepEqual(retained.rows[0].c[0].pattern, stripes);
});

test("sizes anchored pictures from page and margin fractions", () => {
  const name = "Relative.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const picture = () => render().blocks.flatMap(block => block.r ?? []).find(run => run.k === "img");
  const { w, h, order, overlap } = picture();
  assert.deepEqual([w, h, order, overlap], [234, 99, 73, false]);
  call("pageSetup", { width: 720 });
  assert.equal(picture().w, 288);
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(picture().w, 288);
});

test("edits one picture independently of another that uses the same media", () => {
  const name = "floating-picture.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/Rendering/" + name, import.meta.url))));
  const fields = () => call("info").result.forms.filter(field => field.id.startsWith("picture/"));
  const pictures = () => render().blocks.flatMap(block => block.r ?? []).filter(run => run.k === "img");
  assert.equal(pictures().length, 3);
  assert.equal(pictures()[1].id, pictures()[2].id);
  const set = (key, value) => call("fillForm", { id: fields().filter(f => f.id.endsWith("/" + key))[1].id, value });
  const links = () => fields().filter(f => f.id.endsWith("/link")).map(f => f.value);
  const address = "https://example.org/report?a=1&b=2";
  set("link", address);
  set("alt", "Sales & costs");
  set("rotation", "30");
  set("flipH", "1");
  set("decorative", "1");
  assert.equal(pictures()[1].alt, undefined);
  call("undo");
  assert.equal(pictures()[1].alt, "Sales & costs");
  call("redo");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(pictures()[1].alt, undefined);
  assert.equal(pictures()[1].rot, 30);
  assert.equal(pictures()[1].fh, true);
  set("decorative", "0");
  assert.equal(pictures()[1].alt, "Sales & costs");
  assert.equal(pictures()[2].alt, undefined);
  assert.equal(pictures()[2].rot, undefined);
  assert.deepEqual(links(), ["", address, ""]);
  set("link", "");
  call("open", { name }, call("save", { keep: true }).payload);
  assert.deepEqual(links(), ["", "", ""]);
});

test("reports a malformed request rather than trapping", () => {
  const { response } = engine.call({ cmd: "nonsense" });
  assert.equal(response.ok, false);
  assert.ok(response.error.includes("nonsense"));
});

test("clears and refills Pages numbers without losing formats or dependent formulas", () => {
  const name = "Formats.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url))));
  for (const [inputs, totals] of [
    [["", "", ""], ["98765", "$99.00", "12.5%", "98864"]],
    [["100", "$42.00", "40%"], ["98865", "$141.00", "52.5%", "99006"]]
  ]) {
    const { blocks } = render();
    const rows = blocks.find(b => b.rows).rows;
    inputs.forEach((value, i) => { rows[1].c[i + 1].b[0].r[0].t = value; });
    call("edit", { blocks });
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    const reopened = render().blocks.find(b => b.rows).rows;
    assert.deepEqual(reopened[1].c.slice(1, 4).map(c => c.b[0].r[0].t), inputs);
    assert.deepEqual(reopened[3].c.slice(1).map(c => c.b[0].r[0].t), totals);
  }
});

test("updates dependent Pages formulas while protecting calculated cells", () => {
  const name = "Formats.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const { blocks } = render();
  const rows = blocks.find(b => b.rows).rows;
  rows[1].c[1].b[0].r[0].t = "-10.5";
  rows[1].c[3].b[0].r[0].t = "50%";
  call("edit", { blocks });
  const saved = call("save", { keep: true });
  assert.equal(saved.result.format, "pages");
  call("open", { name }, saved.payload);
  const reopened = render().blocks;
  const result = reopened.find(b => b.rows).rows;
  assert.equal(result[1].c[4].b[0].r[0].t, "1224");
  assert.equal(result[3].c[3].b[0].r[0].t, "62.5%");
  assert.equal(result[3].c[4].b[0].r[0].t, "100088");
  result[3].c[4].b[0].r[0].t = "0";
  call("edit", { blocks: reopened });
  assert.equal(engine.call({ cmd: "save", format: "pages" }).response.ok, false);
});

test("creates and clears a Pages crop and keeps it across Word export", () => {
  const name = "Layout.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const picture = () => render().blocks.flatMap(b => b.r ?? []).find(r => r.k === "img" && r.id?.startsWith("rId"));
  const edge = key => call("info").result.forms.find(f => f.id.endsWith("/crop" + key)).id;
  const before = picture();
  call("fillForm", { id: edge("Left"), value: "25" });
  assert.equal(engine.call({ cmd: "fillForm", id: edge("Right"), value: "75" }).response.ok, false);
  call("undo");
  assert.equal(picture().crop, undefined);
  call("redo");
  const saved = call("save", { keep: true });
  assert.equal(saved.result.format, "pages");
  call("open", { name }, saved.payload);
  assert.deepEqual(picture().crop, [0.25, 0, 0, 0]);
  assert.deepEqual([picture().w, picture().fx], [before.w * 0.75, before.fx]);
  const docx = "cropped.docx";
  call("open", { name: docx }, call("save", { format: "docx", keep: true }).payload);
  call("fillForm", { id: edge("Right"), value: "12.5" });
  call("open", { name: docx }, call("save", { keep: true }).payload);
  assert.deepEqual(picture().crop, [0.25, 0, 0.125, 0]);
  assert.equal(picture().w, before.w * 0.625);
  call("open", { name }, saved.payload);
  call("fillForm", { id: edge("Left"), value: "0" });
  call("open", { name }, call("save", { keep: true }).payload);
  assert.equal(picture().crop, undefined);
  assert.deepEqual([picture().w, picture().fx], [before.w, before.fx]);
});

test("keeps leading, intervening and trailing blank Pages sheets in Word copies", () => {
  const name = "BlankPages.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (let pass = 0; pass < 2; pass++) {
    const { blocks } = render();
    assert.deepEqual(blocks.map(b => (b.r ?? []).filter(r => r.k === "img").map(r => r.fixedPage)), [[], [1], [], [3], []]);
    assert.deepEqual(blocks.map(b => b.r?.at(-1)?.k === "page"), [true, true, true, true, false]);
    if (!pass) call("open", { name: "BlankPages.docx" }, call("save", { format: "docx", keep: true }).payload);
  }
});

test("keeps Pages drawings on their assigned pages across a long paragraph", () => {
  const name = "FloatingObjects.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url))));
  const anchors = () => render().blocks.flatMap(b => b.r ?? []).filter(r => r.k === "img").map(r => r.fixedPage);
  assert.deepEqual(anchors(), [0, 0, 0, 1]);
  call("open", { name: "FloatingObjects.docx" }, call("save", { format: "docx", keep: true }).payload);
  assert.deepEqual(anchors(), [0, 0, 0, 1]);
});

test("replaces Pages pictures while retaining their frames and native format", () => {
  const value = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgmMYAAAEwAJd8UM2mAAAAAElFTkSuQmCC";
  let samplePicture;
  for (const name of ["Sample.pages", "FloatingObjects.pages", "Layout.pages", "MaskLayout.pages", "MaskSample.pages", "Adjusted.pages"]) {
    const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
    call("open", { name }, new Uint8Array(bytes));
    const field = call("info").result.forms.find(f => f.id.endsWith("/replace"));
    const picture = () => render().blocks.flatMap(b => b.r ?? []).find(r => r.k === "img" && r.id?.startsWith("rId"));
    const before = picture();
    const data = () => Buffer.from(call("media", { id: picture().id }).payload).toString("base64");
    assert.equal(field.kind, "picture");
    const original = data();
    if (name === "Sample.pages") samplePicture = original;
    if (name === "Adjusted.pages") assert.equal(original, samplePicture);
    assert.equal(engine.call({ cmd: "fillForm", id: field.id, value: "AAAA" }).response.ok, false);
    call("fillForm", { id: field.id, value });
    assert.equal(data(), value);
    call("undo");
    assert.equal(data(), original);
    call("redo");
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    assert.equal(data(), value);
    assert.deepEqual([picture().w, picture().h], [before.w, before.h]);
    if (name.startsWith("Mask")) {
      assert.deepEqual([picture().w, picture().h], [90, 30]);
      assert.deepEqual(picture().crop, [0.125, 0.25, 0.125, 0.25]);
      assert.equal(picture().frameStyle.outline.e.length, 5);
      if (name === "MaskLayout.pages") assert.deepEqual([picture().fx, picture().fy], [87, 123]);
      call("open", { name: "mask.docx" }, call("save", { format: "docx", keep: true }).payload);
      assert.deepEqual(picture().crop, before.crop);
      assert.equal(picture().frameStyle.outline.e.length, 5);
    }
  }
});

test("keeps picture links, descriptions and rotation in the original Pages format", () => {
  for (const name of ["Sample.pages", "FloatingObjects.pages", "Layout.pages"]) {
    const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
    call("open", { name }, new Uint8Array(bytes));
    const field = key => call("info").result.forms.find(f => f.id.startsWith("picture/") && f.id.endsWith("/" + key));
    for (const edits of [{ alt: "図 📷", link: "https://example.org/a?b=1&c=2", rotation: "45" }, { alt: "", link: "" }]) {
      for (const [key, value] of Object.entries(edits)) call("fillForm", { id: field(key).id, value });
      const saved = call("save", { keep: true });
      assert.equal(saved.result.format, "pages");
      call("open", { name }, saved.payload);
      assert.equal(field("alt").value, edits.alt);
      assert.equal(field("link").value, edits.link);
      assert.equal(Number(field("rotation").value), 45);
    }
  }
});

test("retains native Pages footer fields when editing their labels", () => {
  const name = "Fields.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const labels = () => call("info").result.forms.filter(field => field.id.startsWith("margin/"));
  assert.deepEqual(labels().map(f => f.value), ["Page ", " of "]);
  for (const values of [["📘 第", "頁 / 全"], ["Seite ", " von "]]) {
    labels().forEach(({ id }, i) => call("fillForm", { id, value: values[i] }));
    call("undo");
    assert.notEqual(labels()[1].value, values[1]);
    call("redo");
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    assert.deepEqual(labels().map(f => f.value), values);
    assert.equal(render().sections[0].foot.default.t, values[0] + "{PAGE}" + values[1] + "{NUMPAGES}");
  }
});

test("merges and splits native Pages cells without duplicating text", () => {
  const name = "Sample.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/Sample.pages", import.meta.url))));
  const rows = () => render().blocks.find(b => b.rows).rows;
  for (const op of ["mergeCells", "splitCell"]) {
    assert.ok(call("info").result.cellFormats.some(f => f.op === op));
    call("table", { cell: rows()[0].c[0].id, endCell: rows()[1].c.at(-1).id, op });
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    const first = rows()[0].c[0];
    assert.equal(first.span ?? 1, op === "mergeCells" ? 2 : 1);
    assert.equal(first.rowSpan ?? 1, op === "mergeCells" ? 2 : 1);
    assert.deepEqual(first.b.map(p => p.r[0].t), ["A1", "B1", "A2", "B2"]);
    assert.ok(rows()[1].c.every(c => c.b.every(p => p.r.every(r => !r.t))));
  }
});

test("moves Pages formula ranges and refuses to delete a direct dependency", () => {
  const name = "Arithmetic.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/Arithmetic.pages", import.meta.url))));
  const rows = blocks => blocks.find(b => b.rows).rows;
  const run = (blocks, r, c) => rows(blocks)[r].c[c].b[0].r[0];
  const save = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
  };
  for (const op of ["rowBelow", "columnAfter"]) {
    call("table", { cell: rows(render().blocks)[1].c[1].id, op });
    save();
  }
  const { blocks } = render();
  run(blocks, 1, 1).t = "100";
  run(blocks, 2, 1).t = "50";
  call("edit", { blocks });
  save();
  assert.equal(run(render().blocks, 4, 1).t, "98915");
  assert.equal(run(render().blocks, 4, 5).t, "102467.5");
  call("table", { cell: rows(render().blocks)[2].c[1].id, op: "deleteRow" });
  save();
  assert.equal(run(render().blocks, 3, 1).t, "98865");
  call("table", { cell: rows(render().blocks)[1].c[1].id, op: "deleteRow" });
  assert.equal(engine.call({ cmd: "save", format: "pages" }).response.ok, false);
  assert.equal(call("save", { keep: true }).result.format, "docx");
});

for (const name of ["LayoutTable.pages", "GroupedTable.pages"]) {
  test("saves a placed table without creating body text in " + name, () => {
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const anchor = render().blocks[1].position;
    call("pageSetup", { width: 720, left: 90 });
    const save = () => {
      const saved = call("save", { keep: true });
      assert.equal(saved.result.format, "pages");
      call("open", { name }, saved.payload);
      assert.deepEqual(render().blocks[1].position, anchor);
      const setup = call("info").result.pageSetup;
      assert.equal(setup.width, 720);
      assert.equal(setup.left, 90);
    };
    call("table", { cell: render().blocks[1].rows[1].c[1].id, op: "rowBelow" });
    save();
    const { blocks } = render();
    blocks[1].rows[1].c[1].b[0].r[0].t = "100";
    call("edit", { blocks });
    save();
    const table = render().blocks[1];
    assert.equal(table.rows.length, 5);
    assert.equal(table.rows[4].c[4].b[0].r[0].t, "100198.5");
  });
}

test("retains section number restarts and continuous numbering in Pages and Word", () => {
  let name = "Criteria.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  for (const format of ["pages", "docx"]) {
    for (const numberStart of [8, 0, null]) {
      call("pageSetup", { numberSection: 0, numberStart });
      assert.equal(render().sections[0].ns ?? null, numberStart);
      const saved = call("save", { format, keep: true });
      assert.equal(saved.result.format, format);
      name = "Numbers." + format;
      call("open", { name }, saved.payload);
      assert.deepEqual(call("info").result.pageSetup.numberStarts, [numberStart]);
    }
  }
  for (const edit of [{ numberSection: 1, numberStart: 1 }, { numberSection: 0, numberStart: -1 }]) {
    assert.equal(engine.call({ cmd: "pageSetup", ...edit }).response.ok, false);
  }
});

test("restarts Word section numbers independently and supports undo", () => {
  const name = "VerticalSections.docx";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("pageSetup", { numberSection: 0, numberStart: 6 });
  call("pageSetup", { numberSection: 1, numberStart: 7 });
  call("undo");
  assert.deepEqual(call("info").result.pageSetup.numberStarts, [6, null]);
  call("redo");
  const saved = call("save", { keep: true });
  call("open", { name }, saved.payload);
  assert.deepEqual(call("info").result.pageSetup.numberStarts, [6, 7]);
});

test("keeps unsupported Pages setup edits in a Word copy", () => {
  const name = "Criteria.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  call("pageSetup", { gutter: 20, vertical: "center" });
  assert.equal(engine.call({ cmd: "save", format: "pages" }).response.ok, false);
  const saved = call("save", { keep: true });
  assert.equal(saved.result.format, "docx");
  call("open", { name: "Copy.docx" }, saved.payload);
  const setup = call("info").result.pageSetup;
  assert.equal(setup.gutter, 20);
  assert.equal(setup.vertical, "center");
});

test("preserves page-relative tables in Pages layout and Pages '09 body documents", () => {
  for (const [name, x, y] of [["Placed09.pages", 144, 235.5], ["LayoutTable.pages", 99, 177], ["GroupedTable.pages", 124, 209], ["RotatedTable.pages", 124, 209]]) {
    call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
    const { blocks } = render();
    if (name === "RotatedTable.pages") assert.equal(blocks[1].position.rotation, 30);
    assert.equal(blocks[1].position.x, x);
    assert.equal(blocks[1].position.y, y);
    assert.equal(blocks[1].position.horizontal, "page");
    assert.equal(blocks[1].position.vertical, "page");
    const saved = call("save", { format: "docx" });
    call("open", { name: "Placed.docx" }, saved.payload);
    const reopened = render().blocks;
    assert.deepEqual(reopened[1].position, blocks[1].position);
    assert.equal(reopened[1].rows[0].c[0].b[0].r[0].t, name === "Placed09.pages" ? "Placed" : "Item");
  }
});

test("recalculates Pages VLOOKUP and INDEX/MATCH through changes to both table dimensions", () => {
  const name = "Lookup.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const cell = (blocks, r, c) => blocks.find(b => b.rows).rows[r].c[c];
  const save = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
  };
  for (const op of ["rowBelow", "columnAfter"]) {
    call("table", { cell: cell(render().blocks, 1, 1).id, op });
    save();
  }
  for (const [column, input, expected] of [[0, "B", "4938"], [1, "100", "2669"], [0, "A", "100198.5"]]) {
    const { blocks } = render();
    cell(blocks, 1, column).b[0].r[0].t = input;
    call("edit", { blocks });
    save();
    assert.equal(cell(render().blocks, 4, 5).b[0].r[0].t, expected);
  }
});

test("recalculates shared SUMIF formulas when a row label changes after resizing", () => {
  const name = "Criteria.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const cell = (blocks, r, c) => blocks.find(b => b.rows).rows[r].c[c];
  const save = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
  };
  for (const op of ["rowBelow", "columnAfter"]) {
    call("table", { cell: cell(render().blocks, 1, 1).id, op });
    save();
  }
  for (const [label, a, b, sum] of [["B", "101333", "101333", "202666"], ["A", "2469", "98864", "101333"]]) {
    const { blocks } = render();
    cell(blocks, 1, 0).b[0].r[0].t = label;
    call("edit", { blocks });
    save();
    const after = render().blocks;
    assert.equal(cell(after, 1, 5).b[0].r[0].t, a);
    assert.equal(cell(after, 3, 5).b[0].r[0].t, b);
    assert.equal(cell(after, 4, 5).b[0].r[0].t, sum);
  }
});

test("keeps both Pages IF branches live after moving formula cells", () => {
  const name = "Conditional.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const cell = (blocks, r, c) => blocks.find(b => b.rows).rows[r].c[c];
  const save = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
  };
  for (const op of ["rowBelow", "columnAfter"]) {
    call("table", { cell: cell(render().blocks, 1, 1).id, op });
    save();
  }
  for (const [input, expected, total] of [["100", "1135", "99999"], ["2000", "3234.5", "102098.5"]]) {
    const { blocks } = render();
    cell(blocks, 1, 1).b[0].r[0].t = input;
    call("edit", { blocks });
    save();
    const reopened = render().blocks;
    assert.equal(cell(reopened, 1, 5).b[0].r[0].t, expected);
    assert.equal(cell(reopened, 4, 5).b[0].r[0].t, total);
  }
});

test("recalculates a Pages expression and dependent total across repeated saves", () => {
  const name = "Arithmetic.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const run = (blocks, row, column) => blocks.find(b => b.rows).rows[row].c[column].b[0].r[0];
  for (const [input, expected, total] of [["100", "3603.5", "102467.5"], ["2000", "3234.5", "102098.5"]]) {
    const { blocks } = render();
    run(blocks, 1, 1).t = input;
    call("edit", { blocks });
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    const reopened = render().blocks;
    assert.equal(run(reopened, 1, 4).t, expected);
    assert.equal(run(reopened, 3, 4).t, total);
  }
});

test("saves native Pages comments and replies, including reply edits and deletions", () => {
  const name = "Sample.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url))));
  const at = o => ({ p: render().blocks[0].id, o });
  const reopen = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    return call("open", { name }, saved.payload).result.comments;
  };
  call("comment", { op: "add", author: "Ada", text: "Review", a: at(1), f: at(6) });
  const [root] = reopen();
  assert.equal(root.quote, "uarte");
  call("comment", { op: "reply", id: root.id, author: "Bo", text: "Done" });
  const [, reply] = reopen();
  assert.equal(reply.reply, true);
  assert.equal(reply.quote, root.quote);
  call("comment", { op: "edit", id: reply.id, text: "Updated 🎼" });
  const [, edited] = reopen();
  assert.equal(edited.text, "Updated 🎼");
  call("comment", { op: "delete", id: edited.id });
  const remaining = reopen();
  assert.equal(remaining.length, 1);
  call("comment", { op: "add", author: "Ada", text: "Overlap", a: at(3), f: at(8) });
  assert.equal(call("save", { keep: true }).result.format, "docx");
});

test("saves point and range bookmarks in Pages and keeps unsupported references in Word", () => {
  const name = "Sample.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const at = o => ({ p: render().blocks[0].id, o });
  const reopen = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    return call("open", { name }, saved.payload).result.bookmarks.map(({ name, o }) => [name, o]);
  };
  call("bookmark", { op: "add", name: "Place", a: at(1), f: at(4) });
  call("bookmark", { op: "add", name: "Point", a: at(7), f: at(7) });
  assert.deepEqual(reopen(), [["Place", 1], ["Point", 7]]);
  call("bookmark", { op: "rename", name: "Place", value: "Here" });
  assert.deepEqual(reopen(), [["Here", 1], ["Point", 7]]);
  call("bookmark", { op: "delete", name: "Point" });
  assert.deepEqual(reopen(), [["Here", 1]]);
  call("bookmark", { op: "reference", name: "Here", a: at(7) });
  const copy = call("save", { keep: true });
  assert.equal(copy.result.format, "docx");
  call("open", { name: "Copy.docx" }, copy.payload);
  assert.ok(texts()[0].startsWith("Quarteruarly"));
});

test("adds, retargets and removes native Pages links in body text and rich table cells", () => {
  const name = "Sample.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const cell = blocks => blocks.find(b => b.rows).rows[0].c[0].b[0].r[0];
  for (const target of ["https://example.org/score?a=1&b=2", "mailto:scores@example.org", ""]) {
    const { blocks } = render();
    blocks[0].r[0].href = target;
    cell(blocks).href = target;
    cell(blocks).t = "Viola 🎼";
    call("edit", { blocks });
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    const reopened = render().blocks;
    assert.equal(reopened[0].r[0].href ?? "", target);
    assert.equal(cell(reopened).href ?? "", target);
    assert.equal(cell(reopened).t, "Viola 🎼");
  }
  const { blocks } = render();
  blocks[0].r[0].href = "#bookmark";
  call("edit", { blocks });
  assert.equal(call("save", { keep: true }).result.format, "docx");
});

test("edits a second-page text box without replacing the Pages body", () => {
  const name = "TwoPages.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  const { result } = call("open", { name }, new Uint8Array(bytes));
  const field = result.forms.find(f => f.value === "Second page box");
  call("fillForm", { id: field.id, value: "Revised 🎼" });
  call("undo");
  assert.equal(render().blocks[1].r[0].text, "Second page box");
  call("redo");
  const saved = call("save", { keep: true });
  assert.equal(saved.result.format, "pages");
  call("open", { name }, saved.payload);
  const { blocks } = render();
  assert.equal(blocks[0].r[0].text, "First page box");
  assert.equal(blocks[0].r[1].k, "page");
  assert.equal(blocks[1].r[0].text, "Revised 🎼");
  assert.equal(blocks[1].r[0].fy, 72);
  blocks.push({ k: "p", r: [{ k: "t", t: "New paragraph" }] });
  call("edit", { blocks });
  assert.equal(engine.call({ cmd: "save", format: "pages" }).response.ok, false);
  assert.equal(call("save", { keep: true }).result.format, "docx");
});

test("detaches a shared Pages string when editing one cell", () => {
  const name = "SharedCells.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const { blocks } = render();
  const row = blocks.find(b => b.rows).rows[0].c;
  row[1].b[0].r[0].t = "別の値";
  call("edit", { blocks });
  const saved = call("save", { keep: true });
  assert.equal(saved.result.format, "pages");
  call("open", { name }, saved.payload);
  assert.deepEqual(render().blocks.find(b => b.rows).rows[0].c.map(c => c.b[0].r[0].t), ["Shared", "別の値"]);
});

test("removes Pages rows and columns while preserving the remaining shared value", () => {
  const name = "SharedCells.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL("../../../Apple/LibrettoTests/Resources/SharedCells.pages", import.meta.url))));
  const rows = () => render().blocks.find(b => b.rows).rows;
  for (const op of ["deleteColumn", "deleteRow"]) {
    call("table", { cell: rows()[op === "deleteRow" ? 1 : 0].c[0].id, op });
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
  }
  assert.equal(rows().length, 1);
  assert.equal(rows()[0].c.length, 1);
  assert.equal(rows()[0].c[0].b[0].r[0].t, "Shared");
});

test("retains Pages header columns and footer rows through table edits", () => {
  const name = "TableRegions.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const rows = () => render().blocks.find(b => b.rows).rows;
  const save = () => {
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
  };
  for (const op of ["rowAbove", "columnBefore", "rowBelow"]) {
    call("table", { cell: rows().at(op === "rowBelow" ? -1 : 0).c[0].id, op });
  }
  save();
  const expanded = rows();
  assert.deepEqual(expanded.map(r => !!r.hd), [true, true, false, false, false, false]);
  assert.equal(expanded[4].c[4].b[0].r[0].t, "B2");
  call("table", { cell: expanded[0].c[0].id, op: "deleteColumn" });
  call("table", { cell: rows()[5].c[0].id, op: "deleteRow" });
  save();
  assert.equal(rows()[4].c[3].b[0].r[0].t, "B2");
});

test("moves Pages cells into a new tile and back without converting the file", () => {
  const name = "TableBoundary.pages";
  call("open", { name }, new Uint8Array(readFileSync(new URL(name, import.meta.url))));
  const rows = () => render().blocks.find(b => b.rows).rows;
  for (const [op, count] of [["rowBelow", 257], ["deleteRow", 256]]) {
    call("table", { cell: rows()[op === "rowBelow" ? 254 : 255].c[0].id, op });
    const saved = call("save", { keep: true });
    assert.equal(saved.result.format, "pages");
    call("open", { name }, saved.payload);
    const grid = rows();
    assert.equal(grid.length, count);
    assert.equal(grid[254].c[1].b[0].r[0].t, "edge");
    assert.equal(grid.at(-1).c[1].b[0].r[0].t, "B2");
  }
});

test("saves inserted Pages rows and columns and uses a Word copy for unsupported edits", () => {
  const name = "Sample.pages";
  const bytes = readFileSync(new URL("../../../Apple/LibrettoTests/Resources/" + name, import.meta.url));
  call("open", { name }, new Uint8Array(bytes));
  const { blocks } = render();
  const table = blocks.find(b => b.rows);
  const first = table.rows[0].c[0].b[0];
  first.r[0].t = "変更 🎼";
  call("edit", { blocks });
  const saved = call("save", { keep: true });
  assert.equal(saved.result.format, "pages");
  call("open", { name }, saved.payload);
  const cell = render().blocks.find(b => b.rows).rows[0].c[0];
  assert.equal(cell.b[0].r[0].t, "変更 🎼");
  call("table", { cell: cell.id, op: "rowBelow" });
  call("table", { cell: cell.id, op: "columnAfter" });
  const expanded = call("save", { keep: true });
  assert.equal(expanded.result.format, "pages");
  call("open", { name }, expanded.payload);
  const rows = render().blocks.find(b => b.rows).rows;
  assert.equal(rows.length, 3);
  assert.equal(rows[0].c[0].b[0].r[0].t, "変更 🎼");
  assert.equal(rows[2].c[2].b[0].r[0].t, "B2");
  call("table", { cell: rows[0].c[0].id, op: "headerRow" });
  const header = call("save", { keep: true });
  assert.equal(header.result.format, "pages");
  call("open", { name }, header.payload);
  const withHeader = render().blocks.find(b => b.rows).rows;
  assert.equal(withHeader[0].hd, true);
  call("open", { name: "Headers.docx" }, call("save", { format: "docx", keep: true }).payload);
  assert.equal(render().blocks.find(b => b.rows).rows[0].hd, true);
  call("open", { name }, header.payload);
  call("table", { cell: render().blocks.find(b => b.rows).rows[2].c[0].id, op: "headerRow" });
  assert.equal(engine.call({ cmd: "save", format: "pages" }).response.ok, false);
  const copy = call("save", { keep: true });
  assert.equal(copy.result.fileName, "Sample.docx");
  call("open", { name: copy.result.fileName }, copy.payload);
  assert.equal(render().blocks.find(b => b.rows).rows.length, table.rows.length + 1);
});

test("opens a ZIP64 Word file and rejects high-bit sizes without crashing", () => {
  call("new", { name: "Zip64.docx" });
  const first = render().blocks[0];
  call("edit", { blocks: [typed(first, "Zip64 text")] });
  const plain = call("save", { keep: true }).payload;
  const view = new DataView(plain.buffer, plain.byteOffset, plain.byteLength);
  let eocd = plain.length - 22;
  while (eocd >= 0 && view.getUint32(eocd, true) !== 0x06054b50) eocd--;
  assert.ok(eocd >= 0);
  const cdStart = view.getUint32(eocd + 16, true);
  const entryCount = view.getUint16(eocd + 10, true);
  const cdParts = [];
  for (let offset = cdStart; offset + 46 <= eocd && view.getUint32(offset, true) === 0x02014b50; ) {
    const comp = view.getUint32(offset + 20, true);
    const uncomp = view.getUint32(offset + 24, true);
    const nameLen = view.getUint16(offset + 28, true);
    const extraLen = view.getUint16(offset + 30, true);
    const commentLen = view.getUint16(offset + 32, true);
    const localOff = view.getUint32(offset + 42, true);
    const recordLen = 46 + nameLen + extraLen + commentLen;
    const extra = new Uint8Array(28);
    const extraView = new DataView(extra.buffer);
    extraView.setUint16(0, 0x0001, true);
    extraView.setUint16(2, 24, true);
    extraView.setBigUint64(4, BigInt(uncomp), true);
    extraView.setBigUint64(12, BigInt(comp), true);
    extraView.setBigUint64(20, BigInt(localOff), true);
    const out = new Uint8Array(recordLen + extra.length);
    const outView = new DataView(out.buffer);
    out.set(plain.subarray(offset, offset + 46 + nameLen + extraLen), 0);
    out.set(extra, 46 + nameLen + extraLen);
    out.set(plain.subarray(offset + 46 + nameLen + extraLen, offset + recordLen), 46 + nameLen + extraLen + extra.length);
    outView.setUint32(20, 0xffffffff, true);
    outView.setUint32(24, 0xffffffff, true);
    outView.setUint16(30, extraLen + extra.length, true);
    outView.setUint32(42, 0xffffffff, true);
    cdParts.push(out);
    offset += recordLen;
  }
  const cdBytes = new Uint8Array(cdParts.reduce((sum, part) => sum + part.length, 0));
  let pos = 0;
  for (const part of cdParts) { cdBytes.set(part, pos); pos += part.length; }
  const zip64EocdOffset = cdStart + cdBytes.length;
  const zip64Eocd = new Uint8Array(56);
  const z64View = new DataView(zip64Eocd.buffer);
  z64View.setUint32(0, 0x06064b50, true);
  z64View.setBigUint64(4, 44n, true);
  z64View.setUint16(12, 45, true);
  z64View.setUint16(14, 45, true);
  z64View.setBigUint64(24, BigInt(entryCount), true);
  z64View.setBigUint64(32, BigInt(entryCount), true);
  z64View.setBigUint64(40, BigInt(cdBytes.length), true);
  z64View.setBigUint64(48, BigInt(cdStart), true);
  const locator = new Uint8Array(20);
  const locView = new DataView(locator.buffer);
  locView.setUint32(0, 0x07064b50, true);
  locView.setBigUint64(8, BigInt(zip64EocdOffset), true);
  locView.setUint32(16, 1, true);
  const classicEocd = new Uint8Array(plain.subarray(eocd));
  new DataView(classicEocd.buffer).setUint32(16, 0xffffffff, true);
  const zip64 = new Uint8Array(cdStart + cdBytes.length + zip64Eocd.length + locator.length + classicEocd.length);
  zip64.set(plain.subarray(0, cdStart), 0);
  zip64.set(cdBytes, cdStart);
  zip64.set(zip64Eocd, zip64EocdOffset);
  zip64.set(locator, zip64EocdOffset + zip64Eocd.length);
  zip64.set(classicEocd, zip64EocdOffset + zip64Eocd.length + locator.length);

  call("open", { name: "Zip64.docx" }, zip64);
  assert.deepEqual(texts(), ["Zip64 text"]);
  const saved = call("save", { keep: true });
  call("open", { name: "Zip64.docx" }, saved.payload);
  assert.deepEqual(texts(), ["Zip64 text"]);

  for (const field of [20, 24, 42]) {
    const damaged = new Uint8Array(plain);
    new DataView(damaged.buffer).setUint32(cdStart + field, 0x80000000, true);
    assert.equal(engine.call({ cmd: "open", name: "Damaged.docx" }, damaged).response.ok, false);
  }
  const damagedEocd = new Uint8Array(plain);
  new DataView(damagedEocd.buffer).setUint32(eocd + 16, 0x80000000, true);
  assert.equal(engine.call({ cmd: "open", name: "Damaged.docx" }, damagedEocd).response.ok, false);
});

test("rejects edits from another document's drawing or text session", () => {
  call("open", { name: "Target.md" }, new TextEncoder().encode("target one\n\ntarget two\n"));
  call("markdownMode", { mode: "rich" });
  const targetBytes = call("save", { keep: true, format: "docx" }).payload;

  call("new", { name: "Old.docx" });
  const oldDoc = render();
  const [oldFirst] = oldDoc.blocks;
  call("edit", { drawing: oldDoc.drawing, blocks: [typed(oldFirst, "old text")] });

  call("open", { name: "Target.docx" }, targetBytes);
  const beforeRender = engine.call({
    cmd: "edit",
    drawing: oldDoc.drawing,
    blocks: [typed(oldFirst, "old text!")],
  }).response;
  assert.equal(beforeRender.ok, false);

  const newDoc = render();
  assert.notEqual(newDoc.drawing, oldDoc.drawing);
  assert.deepEqual(texts(newDoc), ["target one", "target two"]);

  const afterRender = engine.call({
    cmd: "edit",
    drawing: oldDoc.drawing,
    blocks: [typed(oldFirst, "old text!")],
  }).response;
  assert.equal(afterRender.ok, false);
  assert.deepEqual(texts(), ["target one", "target two"]);

  call("open", { name: "Old.txt" }, new TextEncoder().encode("old plain"));
  const oldText = call("text").result;
  call("open", { name: "New.txt" }, new TextEncoder().encode("new plain"));
  const staleText = engine.call({ cmd: "setText", text: "clobbered", session: oldText.session }).response;
  assert.equal(staleText.ok, false);
  assert.equal(call("text").result.text, "new plain");
});

for (const path of process.argv.slice(2)) {
  test(`opens ${basename(path)}`, () => {
    const bytes = new Uint8Array(readFileSync(path));
    const { result } = call("open", { name: basename(path) }, bytes);
    if (result.isText) {
      assert.equal(typeof call("text").result.text, "string");
    } else {
      const doc = render();
      assert.ok(doc.blocks.length > 0);
      console.log(`  ${doc.blocks.length} blocks, ${result.wordCount} words, ${doc.sections.length} section(s)`);
    }
    const { result: savedFile, payload } = call("save", { keep: true });
    assert.ok(payload.length > 0);
    const reopened = call("open", { name: savedFile.fileName }, payload).result;
    if (!result.isText) {
      assert.ok(render().blocks.length > 0);
      if (result.wordCount > 0) assert.ok(reopened.wordCount > 0);
    }
  });
}

console.log(failures ? `\n${failures} failed.` : "\nAll passed.");
process.exit(failures ? 1 : 0);
