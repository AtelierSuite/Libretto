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
