import { chartImage } from "./chart.js";

const polygons = {
  triangle: [0.5, 0, 1, 1, 0, 1],
  rtTriangle: [0, 0, 1, 1, 0, 1],
  diamond: [0.5, 0, 1, 0.5, 0.5, 1, 0, 0.5],
  parallelogram: [0.25, 0, 1, 0, 0.75, 1, 0, 1],
  trapezoid: [0.2, 0, 0.8, 0, 1, 1, 0, 1],
  homePlate: [0, 0, 0.8, 0, 1, 0.5, 0.8, 1, 0, 1],
  pentagon: [0.5, 0, 1, 0.38, 0.81, 1, 0.19, 1, 0, 0.38],
  hexagon: [0.25, 0, 0.75, 0, 1, 0.5, 0.75, 1, 0.25, 1, 0, 0.5],
  octagon: [0.3, 0, 0.7, 0, 1, 0.3, 1, 0.7, 0.7, 1, 0.3, 1, 0, 0.7, 0, 0.3],
  chevron: [0, 0, 0.75, 0, 1, 0.5, 0.75, 1, 0, 1, 0.25, 0.5],
  rightArrow: [0, 0.25, 0.6, 0.25, 0.6, 0, 1, 0.5, 0.6, 1, 0.6, 0.75, 0, 0.75],
  leftArrow: [1, 0.25, 0.4, 0.25, 0.4, 0, 0, 0.5, 0.4, 1, 0.4, 0.75, 1, 0.75],
  upArrow: [0.25, 1, 0.25, 0.4, 0, 0.4, 0.5, 0, 1, 0.4, 0.75, 0.4, 0.75, 1],
  downArrow: [0.25, 0, 0.25, 0.6, 0, 0.6, 0.5, 1, 1, 0.6, 0.75, 0.6, 0.75, 0],
  plus: [0.35, 0, 0.65, 0, 0.65, 0.35, 1, 0.35, 1, 0.65, 0.65, 0.65, 0.65, 1, 0.35, 1, 0.35, 0.65, 0, 0.65, 0, 0.35, 0.35, 0.35],
};

const aliases = {
  flowChartAlternateProcess: "roundRect", wedgeRoundRectCallout: "roundRect",
  flowChartConnector: "ellipse", wedgeEllipseCallout: "ellipse", cloud: "ellipse",
  flowChartExtract: "triangle", flowChartDecision: "diamond", flowChartInputOutput: "parallelogram", mathPlus: "plus",
};
const lines = new Set(["line", "straightConnector1", "bentConnector2", "bentConnector3", "bentConnector4",
  "bentConnector5", "curvedConnector2", "curvedConnector3", "curvedConnector4", "curvedConnector5"]);
const color = hex => /^[0-9a-f]{6}$/i.test(hex) ? "#" + hex : "currentColor";
const pt = value => value + "pt";

function svg(tag, attributes) {
  const node = document.createElementNS("http://www.w3.org/2000/svg", tag);
  for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
  return node;
}

export function outline({ g, outline }, w, h) {
  if (outline?.w > 0 && outline.h > 0) {
    const x = n => n * w / outline.w, y = n => n * h / outline.h;
    const d = outline.e.map(([op, a, b, c, d, e, f]) => {
      if (op === "Z") return op;
      const end = [x(a), y(b)];
      if (op === "Q") return [op, x(c), y(d), ...end].join(" ");
      if (op === "C") return [op, x(c), y(d), x(e), y(f), ...end].join(" ");
      return [op, ...end].join(" ");
    }).join(" ");
    return svg("path", { d });
  }
  const kind = Object.hasOwn(aliases, g) ? aliases[g] : g;
  if (kind === "ellipse" || kind === "donut") return svg("ellipse", { cx: w / 2, cy: h / 2, rx: w / 2, ry: h / 2 });
  if (lines.has(kind)) {
    if (kind === "bentConnector3") return svg("path", { d: "M0 0 H" + w / 2 + " V" + h + " H" + w });
    if (kind === "curvedConnector3") return svg("path", { d: "M0 0 C" + [w / 2, 0, w / 2, h, w, h].join(" ") });
    return svg("line", { x1: 0, y1: 0, x2: w, y2: h });
  }
  if (kind === "star5") {
    const points = Array.from({ length: 10 }, (_, i) => {
      const r = i % 2 ? 0.2 : 0.5, a = i * Math.PI / 5;
      return [(0.5 + r * Math.sin(a)) * w, (0.53 - r * Math.cos(a)) * h];
    });
    return svg("polygon", { points: points.join(" ") });
  }
  if (Object.hasOwn(polygons, kind)) {
    return svg("polygon", { points: polygons[kind].map((n, i) => n * (i % 2 ? h : w)).join(" ") });
  }
  return svg("rect", { width: w, height: h, rx: kind === "roundRect" ? Math.min(w, h) * 0.16 : 0 });
}

function paint(root, shape, w, h) {
  const { grad, pat, fill } = shape;
  if (lines.has(shape.g)) return "none";
  const id = "fill-" + crypto.randomUUID();
  if (grad?.stops.length) {
    const angle = ((grad.lin?.[0] ?? 0) - (grad.turns ? 0 : shape.rot ?? 0)) * Math.PI / 180;
    let dx = Math.cos(angle), dy = Math.sin(angle);
    if (grad.lin?.[1]) {
      dx *= w;
      dy *= h;
    }
    const factor = (w * Math.abs(dx) + h * Math.abs(dy)) / (2 * (dx * dx + dy * dy));
    const [l, t, r, b] = grad.path ?? [];
    const gradient = grad.path
      ? svg("radialGradient", { id, cx: (1 + l - r) / 2, cy: (1 + t - b) / 2 })
      : svg("linearGradient", { id, gradientUnits: "userSpaceOnUse",
        x1: w / 2 - dx * factor, y1: h / 2 - dy * factor, x2: w / 2 + dx * factor, y2: h / 2 + dy * factor });
    for (const [offset, hex, opacity] of grad.stops) {
      gradient.append(svg("stop", { offset, "stop-color": color(hex), "stop-opacity": opacity }));
    }
    root.append(gradient);
  } else if (pat && !pat.cells.includes("?")) {
    const pattern = svg("pattern", { id, width: 8, height: 8, patternUnits: "userSpaceOnUse" });
    pattern.append(svg("rect", { width: 8, height: 8, fill: color(pat.bg) }));
    for (let i = 0; i < 64; i++) {
      if (pat.cells[i] === "1") pattern.append(svg("rect", { x: i % 8, y: Math.floor(i / 8), width: 1, height: 1, fill: color(pat.fg) }));
    }
    root.append(pattern);
  } else return fill ? color(fill) : "none";
  return "url(#" + id + ")";
}

function arrow(root, path, end, head, ink) {
  const id = "head-" + crypto.randomUUID();
  const marker = svg("marker", { id, markerWidth: head.l, markerHeight: head.w, orient: "auto-start-reverse",
    refX: 10, refY: 5, viewBox: "0 0 10 10", preserveAspectRatio: "none", overflow: "visible" });
  if (head.k === "oval") marker.append(svg("circle", { cx: 5, cy: 5, r: 5, fill: ink }));
  else if (head.k === "arrow") marker.append(svg("path", { d: "M0 0 L10 5 L0 10", fill: "none", stroke: ink, "stroke-width": 2 }));
  else {
    const d = head.k === "diamond" ? "M0 5 L5 0 L10 5 L5 10Z" : head.k === "stealth" ? "M0 0 L10 5 L0 10 L4 5Z" : "M0 0 L10 5 L0 10Z";
    marker.append(svg("path", { d, fill: ink }));
  }
  root.append(marker);
  path.setAttribute("marker-" + end, "url(#" + id + ")");
}

function flowText(box, shape, width, height) {
  const previous = shape.previousBoxes ?? [];
  const count = shape.textColumns ?? 1;
  const gap = Math.min(shape.columnGap ?? 0, Math.max(0, (width - count) / Math.max(1, count - 1)));
  const span = Math.max(1, (width - gap * (count - 1)) / count);
  const probe = box.cloneNode(true);
  Object.assign(probe.style, { position: "fixed", transform: "none", visibility: "hidden", justifyContent: "flex-start" });
  document.body.append(probe);
  box.replaceChildren();
  Object.assign(box.style, { flexDirection: shape.rtlColumns ? "row-reverse" : "row", gap: pt(gap), justifyContent: "flex-start" });
  try {
    for (let i = -previous.length; i < count && probe.firstChild; i++) {
      const [w, h] = i < 0 ? previous.at(i) : [span, height];
      probe.style.width = pt(w);
      probe.style.height = pt(h);
      const column = document.createElement("span");
      Object.assign(column.style, { display: "flex", flexDirection: "column", flex: "none", width: pt(w), overflow: "hidden" });
      const bottom = probe.getBoundingClientRect().bottom + 0.5;
      let overflow = probe.firstChild;
      while (overflow && overflow.getBoundingClientRect().bottom <= bottom) overflow = overflow.nextSibling;
      if (overflow) {
        const walker = document.createTreeWalker(overflow, NodeFilter.SHOW_TEXT);
        const range = document.createRange();
        range.setStart(overflow, 0);
        while (walker.nextNode()) {
          const text = walker.currentNode;
          range.setEnd(text, text.length);
          if (range.getBoundingClientRect().bottom <= bottom) continue;
          let lo = 0, hi = text.length;
          while (lo < hi) {
            const mid = Math.ceil((lo + hi) / 2);
            range.setEnd(text, mid);
            if (range.getBoundingClientRect().bottom <= bottom) lo = mid;
            else hi = mid - 1;
          }
          range.setEnd(text, lo);
          break;
        }
        range.setStart(probe, 0);
        column.append(range.extractContents());
        if (!overflow.textContent && !overflow.querySelector("br")) overflow.remove();
        else if (column.lastChild?.textContent) overflow.style.marginBlockStart = "0";
      } else column.append(...probe.childNodes);
      if (i >= 0) box.append(column);
    }
  } finally {
    probe.remove();
  }
}

function textBox(shape, w, h, scale) {
  const box = document.createElement("span");
  box.className = "pages__shape-text";
  const [l, t, r, b] = shape.ti ?? [7, 4, 7, 4];
  const width = Math.max(1, w - l - r), height = Math.max(1, h - t - b);
  const turn = shape.td === "down" ? 90 : shape.td === "up" ? -90 : 0;
  const anchor = shape.ta ?? (shape.tb ? "t" : "ctr");
  Object.assign(box.style, {
    left: pt((w + l - r) / 2), top: pt((h + t - b) / 2),
    width: pt(turn ? height : width), height: pt(turn ? width : height),
    transform: "translate(-50%, -50%) rotate(" + (turn + (shape.fv ? 180 : 0)) + "deg)",
    justifyContent: anchor === "ctr" ? "safe center" : anchor === "b" ? "safe flex-end" : "flex-start",
    color: shape.tc ? color(shape.tc) : shape.fill && !shape.tb ? "white" : "inherit",
    fontSize: pt((shape.fs ?? 11) * scale),
  });
  for (const p of shape.paras ?? [{ runs: [{ t: shape.text }] }]) {
    const paragraph = document.createElement("span");
    paragraph.style.flex = "none";
    paragraph.style.marginBlock = pt((p.sb ?? 0) * scale) + " " + pt((p.sa ?? 0) * scale);
    paragraph.style.textAlign = p.al === "both" ? "justify" : p.al ?? (shape.tb ? "start" : "center");
    if (p.lh) paragraph.style.lineHeight = p.lh;
    for (const run of p.runs) {
      const part = document.createElement("span");
      part.textContent = run.t;
      if (run.f) part.style.fontFamily = run.f;
      if (run.z) part.style.fontSize = pt(run.z * scale);
      if (run.c) part.style.color = color(run.c);
      if (run.b) part.style.fontWeight = "bold";
      if (run.i) part.style.fontStyle = "italic";
      part.style.textDecoration = [run.u && "underline", run.x && "line-through"].filter(Boolean).join(" ");
      paragraph.append(part);
    }
    if (!paragraph.textContent) paragraph.append(document.createElement("br"));
    box.append(paragraph);
  }
  if (shape.previousBoxes || shape.textColumns) flowText(box, shape, turn ? height : width, turn ? width : height);
  return box;
}

function drawShape(shape, [x, y, w, h], scale) {
  const frame = document.createElement("span");
  frame.className = "pages__shape";
  Object.assign(frame.style, { left: pt(x), top: pt(y), width: pt(w), height: pt(h), transform: "rotate(" + (shape.rot ?? 0) + "deg)" });
  if (shape.media) {
    const image = shape.media.chart ? chartImage(shape.media) : document.createElement("img");
    if (image) {
      if (shape.media.id) image.dataset.picture = shape.media.id;
      image.alt = shape.text || image.alt;
      image.draggable = false;
      Object.assign(image.style, { width: "100%", height: "100%", transform: "scale(" + [shape.fh ? -1 : 1, shape.fv ? -1 : 1] + ")" });
      frame.append(image);
    }
    return frame;
  }
  const root = svg("svg", { width: "100%", height: "100%", viewBox: "0 0 " + w + " " + h, overflow: "visible" });
  if (lines.has(shape.g)) {
    root.setAttribute("preserveAspectRatio", "none");
    root.style.display = "block";
  }
  const path = outline(shape, w, h);
  path.setAttribute("fill", paint(root, shape, w, h));
  path.setAttribute("fill-opacity", shape.fa ?? 1);
  if (shape.line && shape.lw > 0) {
    const ink = color(shape.line);
    path.setAttribute("stroke", ink);
    path.setAttribute("stroke-width", shape.lw);
    path.setAttribute("stroke-opacity", shape.la ?? 1);
    if (shape.caps) path.setAttribute("stroke-linecap", "round");
    if (shape.dash) path.setAttribute("stroke-dasharray", shape.dash.map(d => d * shape.lw).join(" "));
    if (shape.ls) arrow(root, path, "start", shape.ls, ink);
    if (shape.le) arrow(root, path, "end", shape.le, ink);
  }
  if (shape.fh || shape.fv) {
    path.setAttribute("transform", "translate(" + [shape.fh ? w : 0, shape.fv ? h : 0] + ") scale(" + [shape.fh ? -1 : 1, shape.fv ? -1 : 1] + ")");
  }
  root.append(path);
  const effects = [];
  for (const effect of [shape.glow, shape.shadow]) {
    if (!effect) continue;
    const angle = (effect.t ? 0 : -(shape.rot ?? 0)) * Math.PI / 180;
    const { x = 0, y = 0, a, c } = effect;
    const dx = pt(x * Math.cos(angle) - y * Math.sin(angle));
    const dy = pt(x * Math.sin(angle) + y * Math.cos(angle));
    effects.push("drop-shadow(" + dx + " " + dy + " " + pt((effect.b ?? effect.r) / 2) + " color-mix(in srgb, " + color(c) + " " + a * 100 + "%, transparent))");
  }
  root.style.filter = effects.join(" ");
  frame.append(root);
  if (shape.text) frame.append(textBox(shape, w, h, scale));
  return frame;
}

export function drawObject(box, run) {
  const { shape, diagram, group, w, h } = run;
  if (shape) {
    if (shape.rot && run.wrap === "topAndBottom") {
      const angle = shape.rot * Math.PI / 180;
      const overhang = Math.max(0, (Math.abs(w * Math.sin(angle)) + Math.abs(h * Math.cos(angle)) - h) / 2);
      box.style.marginBlock = pt(overhang);
    }
    box.append(drawShape(shape, [0, 0, w, h], 1));
  } else {
    const shapes = (diagram ?? group?.shapes ?? []).filter(s => s.frame);
    if (!shapes.length) return false;
    const width = group?.w ?? shapes.reduce((m, s) => Math.max(m, s.frame[0] + s.frame[2]), 1);
    const height = group?.h ?? shapes.reduce((m, s) => Math.max(m, s.frame[1] + s.frame[3]), 1);
    if (!(width > 0 && height > 0)) return false;
    const reach = group ? 0 : shapes.reduce((margin, shape) => Math.max(margin,
      Math.max(shape.ls?.w ?? 0, shape.ls?.l ?? 0, shape.le?.w ?? 0, shape.le?.l ?? 0) * (shape.lw ?? 1) / 2), 0);
    const padding = Math.min(reach, w / 4, h / 4);
    const scale = Math.min((w - 2 * padding) / width, (h - 2 * padding) / height);
    const sx = group ? w / width : scale, sy = group ? h / height : scale;
    for (const s of shapes) {
      const [x, y, width, height] = s.frame;
      box.append(drawShape(s, [padding + x * sx, padding + y * sy, width * sx, height * sy], group ? 1 : scale));
    }
  }
  box.classList.add("pages__drawing");
  box.setAttribute("role", "img");
  const label = shape?.previousBoxes ? box.textContent : run.text;
  box.setAttribute("aria-label", run.alt || label || "");
  return true;
}
