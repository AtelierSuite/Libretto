let mathFont;
export function loadMathFont() {
  if (!mathFont) {
    const url = new URL("./fonts/STIXTwoMath.woff", import.meta.url);
    const face = new FontFace("STIX Two Math", 'url("' + url.href + '")');
    document.fonts.add(face);
    mathFont = face.load().catch(() => null);
  }
  return mathFont;
}

function math(tag, children, attrs = {}) {
  const node = document.createElementNS("http://www.w3.org/1998/Math/MathML", tag);
  for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
  for (const child of children) if (child != null) node.append(child);
  return node;
}

const enabled = value => value != null && !["0", "false", "off"].includes(value);
const row = (...children) => math("mrow", children);
const op = (text, attrs) => math("mo", [text], attrs);
const operators = /^[+=−\-±∓×÷·⋅∗≠≈≤≥<>∈∉∪∩→←↔⇒⇔⊂⊃≡∝]$/u;
const accents = new Map([
  ["^", "\u0302"], ["~", "\u0303"], ["\u0307", "˙"], ["\u0308", "¨"], ["\u0301", "´"],
  ["\u0300", "`"], ["\u20d7", "→"], ["\u030c", "ˇ"], ["\u0306", "˘"], ["\u0304", "\u0305"], ["¯", "\u0305"],
]);

const runText = node => node.glyphs ?? (node.c ?? []).map(t => t.t ?? "").join("");

function textRun(text, p, normal, styled = false) {
  if (enabled(p.nor) || enabled(p.lit)) return [math("mtext", [text])];
  const result = [];
  for (const [part] of text.matchAll(/\p{N}+(?:[.,]\p{N}+)?|\s+|\P{M}\p{M}*|\p{M}/gu)) {
    if (/^\s/u.test(part)) result.push(math("mspace", [], { width: part.length * 0.25 + "em" }));
    else if (/^\p{N}/u.test(part)) result.push(math("mn", [part]));
    else if (/^\p{L}/u.test(part)) {
      const plain = styled || normal || p.sty === "p" || p.sty === "b";
      const letter = math("mi", [part], plain ? { mathvariant: "normal" } : {});
      if (!styled && (p.sty === "b" || p.sty === "bi")) letter.style.fontWeight = "bold";
      result.push(letter);
    } else result.push(op(part === "-" ? "−" : part));
  }
  return result;
}

function arrayCells(entry, display) {
  const cells = [[]];
  for (const child of entry.c ?? []) {
    if (child.alignmentPoint) cells.push([]);
    if (child.k !== "r") {
      cells.at(-1).push(expression(child, display));
      continue;
    }
    const parts = runText(child).split("&");
    parts.forEach((part, i) => {
      if (i) cells.push([]);
      cells.at(-1).push(...textRun(part, child.p ?? {}, false, !!child.glyphs));
    });
  }
  return cells.map((parts, i) => {
    const cell = math("mtd", [row(...parts)]);
    cell.style.textAlign = cells.length === 1 ? "center" : i % 2 ? "left" : "right";
    return cell;
  });
}

function expression(node, display, normal = false) {
  const { k, c = [], p = {} } = node;
  const get = key => c.find(child => child.k === key);
  const part = key => get(key) ? expression(get(key), display, key === "fName") : row();
  const base = () => part("e");
  switch (k) {
    case "r": return row(...textRun(runText(node), p, normal, !!node.glyphs));
    case "f": {
      const a = part("num"), b = part("den");
      if (display && enabled(p.smallFrac)) {
        for (const child of [a, b]) {
          child.setAttribute("scriptlevel", "+1");
          child.setAttribute("displaystyle", "false");
        }
      }
      if (p.type === "lin") return row(a, op("/"), b);
      if (p.type === "skw") return row(math("msup", [row(), a]), op("⁄"), math("msub", [row(), b]));
      return math("mfrac", [a, b], p.type === "noBar" ? { linethickness: 0 } : {});
    }
    case "sSup": return math("msup", [base(), part("sup")]);
    case "sSub": return math("msub", [base(), part("sub")]);
    case "sSubSup": return math("msubsup", [base(), part("sub"), part("sup")]);
    case "sPre": return math("mmultiscripts", [base(), math("mprescripts", []), part("sub"), part("sup")]);
    case "rad": return enabled(p.degHide) || !get("deg")?.c?.length
      ? math("msqrt", [base()]) : math("mroot", [base(), part("deg")]);
    case "nary": {
      const symbol = p.chr ?? "∫";
      const stacked = display && (p.limLoc ?? (/[∫-∳⨌]/u.test(symbol) ? "subSup" : "undOvr")) === "undOvr";
      const operator = op(symbol, { largeop: display, movablelimits: false, stretchy: enabled(p.grow) });
      const sub = !enabled(p.subHide) && get("sub")?.c?.length;
      const sup = !enabled(p.supHide) && get("sup")?.c?.length;
      const tag = stacked ? (sub && sup ? "munderover" : sub ? "munder" : "mover")
        : (sub && sup ? "msubsup" : sub ? "msub" : "msup");
      const limits = [operator];
      if (sub) limits.push(part("sub"));
      if (sup) limits.push(part("sup"));
      return row(limits.length > 1 ? math(tag, limits) : operator, base());
    }
    case "d": {
      const fence = s => s ? op(s, { stretchy: enabled(p.grow ?? "1"), fence: true }) : null;
      const items = [fence(p.begChr ?? "(")];
      for (const e of c.filter(child => child.k === "e")) {
        if (items.length > 1) items.push(fence(p.sepChr ?? "|"));
        items.push(expression(e, display));
      }
      return row(...items, fence(p.endChr ?? ")"));
    }
    case "func": return row(part("fName"), op("⁡"), base());
    case "acc": {
      const mark = p.chr ?? "^";
      return math("mover", [base(), op(accents.get(mark) ?? mark, { stretchy: true })], { accent: true });
    }
    case "bar":
    case "groupChr": {
      const above = p.pos === "top";
      const mark = k === "bar" ? (above ? "\u0305" : "_") : p.chr ?? (above ? "⏞" : "⏟");
      return math(above ? "mover" : "munder", [base(), op(mark, { stretchy: true })], { [above ? "accent" : "accentunder"]: true });
    }
    case "limLow":
    case "limUpp": return math(k === "limLow" ? "munder" : "mover", [base(), part("lim")]);
    case "m":
    case "eqArr": {
      const rows = k === "m" ? c.filter(r => r.k === "mr").map(r =>
        (r.c ?? []).filter(e => e.k === "e").map(e => math("mtd", [expression(e, display)])))
        : c.filter(e => e.k === "e").map(e => arrayCells(e, display));
      const grid = node.grid;
      const columns = rows.reduce((max, cells) => Math.max(max, cells.length), 0);
      const table = math("mtable", rows.map((cells, i) => {
        if (k === "eqArr" && cells.length === 1 && columns > 1) cells[0].setAttribute("columnspan", columns);
        if (grid) cells.forEach((cell, j) => {
          const right = j < cells.length - 1;
          if (k === "m") cell.style.textAlign = grid.align[j] ?? "center";
          cell.style.padding = "0";
          if (i) cell.style.paddingTop = `calc(${grid.rowEm}em + ${grid.rowPt}pt)`;
          if (right) cell.style.paddingRight = `calc(${grid.colEm}em + ${grid.colPt}pt)`;
          if (right && grid.advance) {
            cell.style.boxSizing = "border-box";
            cell.style.width = `${grid.advance}pt`;
          }
        });
        return math("mtr", cells);
      }));
      if (k === "eqArr" && columns > 1 && rows.some(cells => cells.length === 1)) {
        table.dataset.mixedArray = "";
      }
      if (p.baseJc === "top") table.setAttribute("align", "baseline 1");
      if (["bot", "bottom"].includes(p.baseJc)) table.setAttribute("align", "baseline -1");
      return table;
    }
    case "borderBox": {
      const box = base();
      box.style.border = "max(1px, 0.055em) solid currentColor";
      box.style.padding = "0.15em";
      for (const side of ["Top", "Bot", "Left", "Right"]) {
        if (enabled(p["hide" + side])) box.style["border" + (side === "Bot" ? "Bottom" : side) + "Color"] = "transparent";
      }
      const strikes = [];
      for (const [key, direction] of [["H", "bottom"], ["V", "right"], ["BLTR", "bottom right"], ["TLBR", "top right"]]) {
        if (enabled(p["strike" + key])) strikes.push("linear-gradient(to " + direction
          + ", transparent calc(50% - 0.03em), currentColor calc(50% - 0.02em), currentColor calc(50% + 0.02em), transparent calc(50% + 0.03em))");
      }
      if (strikes.length) {
        box.style.backgroundImage = strikes.join(",");
        box.style.backgroundRepeat = "no-repeat";
        box.style.backgroundOrigin = "border-box";
      }
      return box;
    }
    case "phant": {
      const content = enabled(p.show ?? "1") ? base() : math("mphantom", [base()]);
      const sizes = {};
      if (enabled(p.zeroWid)) sizes.width = 0;
      if (enabled(p.zeroAsc)) sizes.height = 0;
      if (enabled(p.zeroDesc)) sizes.depth = 0;
      return math("mpadded", [content], sizes);
    }
    default: return row(...c.map(child => expression(child, display, normal)));
  }
}

const wrapping = new WeakMap();

function wrapDisplay(group, zoom) {
  const data = wrapping.get(group);
  if (!data) return;
  const { terms, options } = data;
  const available = group.parentElement.getBoundingClientRect().width / zoom;
  if (!(available > 0)) return;
  const after = options.brkBin === "after", repeat = options.brkBin === "repeat";
  const indentation = Number(options.wrapIndent ?? 0) / 15;
  const width = element => {
    if (!element) return 0;
    const style = getComputedStyle(element);
    return element.getBoundingClientRect().width / zoom + parseFloat(style.marginLeft) + parseFloat(style.marginRight);
  };
  for (const { mark } of terms) {
    if (mark?.dataset.minus) {
      mark.firstElementChild.textContent = "−";
      delete mark.dataset.minus;
    }
  }
  const sizes = terms.map(({ mark, value }) => ({ mark: width(mark), value: width(value) }));
  const rows = [];
  let line, used, anchors;
  function start(inset, right) {
    line = document.createElement("span");
    line.style.display = "block";
    line.style.whiteSpace = "nowrap";
    if (inset) line.style.paddingLeft = inset + "px";
    if (right) line.style.textAlign = "right";
    anchors = [];
    used = inset;
    rows.push(line);
  }
  function add(mark, size, replacement) {
    if (!mark) return;
    if (replacement) {
      mark = mark.cloneNode(true);
      mark.firstElementChild.textContent = "+";
    }
    anchors.push(used);
    line.append(mark);
    used += size;
  }
  start(0, false);
  for (const [i, { mark, value, forced }] of terms.entries()) {
    const size = sizes[i];
    const reserve = after || repeat ? sizes[i + 1]?.mark ?? 0 : 0;
    const required = size.mark + size.value + reserve;
    if (line.childElementCount && (forced != null || used + required > available)) {
      const anchor = anchors[Number(forced) - 1];
      const minus = repeat && mark?.textContent === "−";
      if (after || repeat) add(repeat ? mark?.cloneNode(true) : mark, size.mark, minus && options.brkBinSub === "+-");
      const remaining = available - required + (after ? size.mark : 0);
      start(Math.max(0, Math.min(remaining, anchor ?? indentation)), anchor == null && enabled(options.wrapRight));
      if (!after) {
        if (minus && options.brkBinSub === "-+") {
          mark.firstElementChild.textContent = "+";
          mark.dataset.minus = "1";
        }
        add(mark, size.mark);
      }
    } else add(mark, size.mark);
    if (value) line.append(value);
    used += size.value;
  }
  group.replaceChildren(...rows);
}

function displayLine(equation, options = {}) {
  const group = document.createElement("span");
  let line = document.createElement("span");
  group.append(line);
  let parts = [], operator = false;
  function flush() {
    if (parts.length) {
      const term = math("math", parts, { displaystyle: true });
      if (operator) term.setAttribute("data-operator", "");
      line.append(term);
    }
    parts = [];
    operator = false;
  }
  function startOperator() {
    flush();
    if (line.childElementCount) line.append(document.createElement("wbr"));
    operator = true;
  }
  let unary = true;
  for (const node of equation.c ?? []) {
    if (enabled(node.p?.brk)) {
      flush();
      if (line.childElementCount) {
        line = document.createElement("span");
        line.dataset.alignAt = node.p.alnAt ?? "0";
        group.append(line);
      }
    }
    if (node.k !== "r") {
      if (enabled(node.p?.opEmu)) startOperator();
      parts.push(expression(node, true));
      unary = false;
      continue;
    }
    for (const item of textRun(runText(node), node.p ?? {}, false, !!node.glyphs)) {
      const op = item.localName === "mo" && operators.test(item.textContent);
      if (op && (!unary || !/^[+−±∓]$/.test(item.textContent))) startOperator();
      if (item.localName !== "mspace") unary = op || /^[([{⟨,;]$/.test(item.textContent);
      parts.push(item);
    }
  }
  flush();
  if (options.brkBin || options.wrapIndent || options.wrapRight) {
    const terms = [];
    for (const row of group.children) {
      let forced = row.dataset.alignAt;
      for (const value of row.querySelectorAll("math")) {
        let mark;
        if (value.hasAttribute("data-operator")) {
          mark = math("math", [value.firstElementChild], { displaystyle: true });
          value.before(mark);
        }
        terms.push({ mark, value: value.childElementCount ? value : null, forced });
        forced = undefined;
      }
    }
    group.dataset.wrapMath = "";
    wrapping.set(group, { terms, options });
  } else if (group.childElementCount > 1) group.className = "pages__manual-equation";
  return group;
}

export function alignEquations(flow, zoom) {
  // Chromium lays out MathML cells at the left edge even with text-align set.
  const contents = [...flow.querySelectorAll("mtable > mtr > mtd > mrow:only-child")];
  for (const content of contents) content.style.translate = "";
  // Spanning rows can distribute extra space unevenly across the alignment columns.
  const arrayShifts = new Map();
  for (const table of flow.querySelectorAll("mtable[data-mixed-array]")) {
    const widths = [];
    const pieces = [];
    for (const line of table.children) {
      if (line.children.length === 1) continue;
      [...line.children].forEach((cell, column) => {
        const content = cell.firstElementChild;
        const bounds = content.getBoundingClientRect();
        widths[column] = Math.max(widths[column] ?? 0, bounds.width);
        pieces.push({ content, bounds, column });
      });
    }
    const bounds = table.getBoundingClientRect();
    const edges = [bounds.left + (bounds.width - widths.reduce((sum, w) => sum + w, 0)) / 2];
    for (const width of widths) edges.push(edges.at(-1) + width);
    for (const { content, bounds, column } of pieces) {
      const shift = column % 2 ? edges[column] - bounds.left : edges[column + 1] - bounds.right;
      arrayShifts.set(content, shift / zoom);
    }
  }
  const shifts = contents.map(content => {
    if (arrayShifts.has(content)) return arrayShifts.get(content);
    const cell = content.parentElement;
    const style = getComputedStyle(cell);
    const bounds = cell.getBoundingClientRect();
    const run = content.getBoundingClientRect();
    const room = (bounds.width - run.width) / zoom - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
    const offset = style.textAlign === "right" ? room : style.textAlign === "center" ? room / 2 : 0;
    return (bounds.left - run.left) / zoom + parseFloat(style.paddingLeft) + offset;
  });
  contents.forEach((content, i) => {
    if (Math.abs(shifts[i]) > 0.1) content.style.translate = shifts[i] + "px";
  });
  for (const group of flow.querySelectorAll("[data-wrap-math]")) wrapDisplay(group, zoom);
  for (const group of flow.querySelectorAll(".pages__manual-equation")) {
    const available = group.parentElement.getBoundingClientRect().width / zoom;
    for (const line of group.children) line.style.paddingLeft = "";
    for (const line of group.children) {
      const previous = line.previousElementSibling;
      const index = Number(line.dataset.alignAt);
      if (!previous || !Number.isInteger(index) || index < 1 || !line.firstElementChild) continue;
      const last = previous.lastElementChild.getBoundingClientRect();
      const middle = (last.top + last.bottom) / 2;
      const operators = [...previous.querySelectorAll("[data-operator]")].filter(term => {
        const bounds = term.getBoundingClientRect();
        return bounds.top <= middle && middle <= bounds.bottom;
      });
      const target = operators[index - 1];
      if (!target) continue;
      const start = line.firstElementChild.getBoundingClientRect();
      const symbolLeft = term => (term.querySelector("mo") ?? term).getBoundingClientRect().left;
      const offset = (symbolLeft(target) - symbolLeft(line.firstElementChild)) / zoom;
      const room = available - start.width / zoom - parseFloat(getComputedStyle(group).fontSize) * 0.16;
      line.style.paddingLeft = Math.max(0, Math.min(room, offset)) + "px";
    }
  }
}

export function drawEquation(element, run) {
  element.dataset.linear = run.t ?? "";
  element.setAttribute("aria-label", run.t ?? "");
  if (run.math.k === "oMathPara") {
    element.classList.add("pages__display-equation");
    const align = run.math.p?.jc;
    element.style.textAlign = align === "left" || align === "right" ? align : "center";
    for (const equation of run.math.c ?? []) {
      if (equation.k !== "oMath") continue;
      const group = displayLine(equation, run.math.p);
      if (align === "left") group.style.marginLeft = "0";
      if (align === "right") group.style.marginRight = "0";
      element.append(group);
    }
  } else element.append(math("math", [expression(run.math, false)]));
  if (!element.childElementCount) element.textContent = run.t ?? "";
}
