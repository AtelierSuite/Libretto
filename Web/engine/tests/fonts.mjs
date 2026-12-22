import assert from "node:assert/strict";

globalThis.window = {};
const { substitutions } = await import("../../app/fonts.js");
const probes = [];
const installed = name => {
  probes.push(name);
  return name === "Georgia";
};
const looks = [
  {},
  { f: '"Georgia", serif' },
  { f: '"Cambria", "Caladea", "Georgia", serif' },
  { f: '"Cambria", "Caladea", "Georgia", serif' },
  { f: '"Missing Family", system-ui, sans-serif' },
  { f: '"Missing, Family", serif' },
];
assert.deepEqual(substitutions(looks, installed), [
  ["Cambria", "Georgia"],
  ["Missing Family", null],
  ["Missing, Family", "serif"],
]);
assert.equal(probes.length, new Set(probes).size);
assert.deepEqual(substitutions(looks, () => true), []);

const { loadDocumentFonts } = await import("../../app/fonts.js");
const loaded = [];
globalThis.FontFace = class {
  constructor(family, source, descriptors) { Object.assign(this, { family, source, ...descriptors }); }
  async load() { return this; }
};
globalThis.document = {
  createElement: () => ({ getContext: () => ({ measureText: () => ({ width: 10 }) }) }),
  fonts: { add: face => loaded.push(face) },
};
assert.equal(loadDocumentFonts(looks), null);
const calibri = [{ f: '"Calibri", "Carlito", system-ui, sans-serif' }];
const pending = loadDocumentFonts(calibri);
assert.equal(loadDocumentFonts(calibri), pending);
await pending;
assert.deepEqual(loaded.map(face => [face.weight, face.style]), [
  ["400", "normal"], ["700", "normal"], ["400", "italic"], ["700", "italic"],
]);
assert.deepEqual(substitutions(calibri, name => loaded.some(face => face.family === name)), [["Calibri", "Carlito"]]);
