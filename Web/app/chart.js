const palette = ["4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47", "264478", "9E480E"];
const number = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 });

export function chartImage({ chart, w, h, alt, decorative }) {
  if (!(w > 0 && h > 0) || !chart.series.length) return null;
  const canvas = document.createElement("canvas");
  const scale = Math.min(3, 2048 / Math.max(w, h));
  canvas.width = Math.ceil(w * scale);
  canvas.height = Math.ceil(h * scale);
  const ctx = canvas.getContext("2d");
  if (!ctx) return null;
  ctx.scale(scale, scale);
  ctx.fillStyle = "white";
  ctx.fillRect(0, 0, w, h);
  const { series, cats, kind, legend } = chart;
  const round = kind === "pie" || kind === "doughnut";
  const color = i => "#" + (series[i]?.c ?? palette[i % palette.length]);
  const slice = (i, ring = 0) => "#" + (series[ring].pc?.[i] ?? palette[i % palette.length]);
  function label(text, x, y, width, align = "center") {
    ctx.fillStyle = "#444";
    ctx.textAlign = align;
    ctx.textBaseline = "middle";
    ctx.fillText(text, x, y, Math.max(1, width));
  }
  function path(points, stroke, width = 0.5, fill) {
    if (!points.length) return;
    ctx.beginPath();
    for (const [x, y] of points) ctx.lineTo(x, y);
    if (fill) {
      ctx.fillStyle = fill;
      ctx.fill();
    }
    if (!stroke) return;
    ctx.strokeStyle = stroke;
    ctx.lineWidth = width;
    ctx.stroke();
  }
  function dot(x, y, radius, fill) {
    ctx.beginPath();
    ctx.arc(x, y, radius, 0, Math.PI * 2);
    ctx.fillStyle = fill;
    ctx.fill();
  }
  let left = 8, top = 8, right = w - 8, bottom = h - 8;
  if (chart.title) {
    ctx.font = "bold 11px sans-serif";
    label(chart.title, w / 2, top + 7, w - 16);
    top += 20;
  }
  ctx.font = "8px sans-serif";
  const names = chart.surface?.ranges ?? (round ? cats : series.map(s => s.n));
  if (legend && names.length) {
    const side = legend === "l" || legend === "r";
    const width = side ? Math.min(w / 3, names.reduce((m, n) => Math.max(m, ctx.measureText(n).width + 18), 18)) : (right - left) / names.length;
    const x = legend === "r" ? right - width : left;
    const y = legend === "b" ? bottom - 12 : top;
    names.forEach((name, i) => {
      const a = x + (side ? 0 : i * width), b = y + (side ? i * 13 : 0);
      ctx.fillStyle = chart.surface ? "#" + chart.surface.colors[i] : round ? slice(i) : color(i);
      ctx.fillRect(a, b + 2, 8, 8);
      label(name, a + 11, b + 6, width - 14, "left");
    });
    if (legend === "l") left += width;
    else if (legend === "r") right -= width;
    else if (legend === "t") top += 16;
    else bottom -= 16;
  }
  const size = Math.min(right - left, bottom - top);
  if (size <= 0) return null;
  const cx = (left + right) / 2, cy = (top + bottom) / 2;
  const count = series.reduce((n, s) => Math.max(n, s.v.length), cats.length);
  const grid = "#dadada";
  const tickWidth = labels => Math.max(26, Math.min((right - left) / 4,
    Math.ceil(Math.max(0, ...(labels ?? []).map(label => ctx.measureText(label).width))) + 2));
  const primaryWidth = tickWidth(chart.yTickLabels), secondaryWidth = tickWidth(chart.secondaryTickLabels);
  function dataLabels(point, bounds = [left, top, right, bottom]) {
    const [l, t, r, b] = bounds;
    if (!chart.labels || r - l < 8 || b - t < 12) return;
    ctx.globalAlpha = 1;
    for (const [text, px, py, dx, dy] of chart.labels) {
      const lines = text.split(/[\r\n]+/).filter(Boolean).slice(0, 4);
      const width = Math.min(r - l, Math.ceil(Math.max(0, ...lines.map(line => ctx.measureText(line).width))) + 6);
      const height = lines.length * 10 + 2;
      const [x, y] = point(px, py);
      const a = Math.max(l, Math.min(r - width, x + dx * (width / 2 + 2) - width / 2));
      const z = Math.max(t, Math.min(b - height, y + dy * (height / 2 + 2) - height / 2));
      ctx.fillStyle = "#ffffffe0";
      ctx.fillRect(a, z, width, Math.min(height, b - t));
      lines.forEach((line, i) => {
        if (z + 10 * (i + 1) <= b) label(line, a + width / 2, z + 6 + 10 * i, width - 2);
      });
    }
  }
  if (chart.surface) {
    const dx = Math.min(24, (right - left) * 0.12), dy = Math.min(17, (bottom - top) * 0.12);
    const point = (x, y) => [left + dx + x * (right - left - 2 * dx), top + dy + y * (bottom - top - 2 * dy)];
    for (const mark of chart.surface.marks) {
      const ink = "#" + chart.surface.colors[mark[0]];
      const points = [];
      for (let i = 1; i < mark.length; i += 2) points.push(point(mark[i], mark[i + 1]));
      if (points.length === 2) path(points, ink, 1);
      else path([...points, points[0]], ink, 0.4, ink);
    }
    for (const [x, y, text] of chart.surface.labels) label(text, ...point(x, y), 44);
  } else if (round) {
    const radii = chart.radii;
    for (let ring = radii ? series.length - 1 : 0; ring >= 0; ring--) {
      const radius = size / 2 * (radii?.[ring + 1] ?? 1);
      const total = series[ring].v.reduce((sum, v) => sum + Math.max(0, v), 0);
      if (radii) dot(cx, cy, radius, "white");
      let angle = -Math.PI / 2;
      series[ring].v.forEach((v, i) => {
        if (!(v > 0)) return;
        const end = angle + v / total * 2 * Math.PI;
        ctx.beginPath();
        ctx.moveTo(cx, cy);
        ctx.arc(cx, cy, radius, angle, end);
        ctx.fillStyle = slice(i, ring);
        ctx.fill();
        if (radii) { ctx.strokeStyle = "white"; ctx.stroke(); }
        angle = end;
      });
    }
    if (kind === "doughnut") dot(cx, cy, size / 2 * (radii?.[0] ?? 0.5), "white");
    dataLabels((x, y) => [cx + (x - 0.5) * size, cy + (y - 0.5) * size]);
  } else if (kind === "bubble" || kind === "scatter") {
    if (!chart.xTicks || !chart.yTicks) return null;
    const unit = size / 12;
    let pad = 3;
    for (const s of series) for (const m of s.markers ?? []) pad = Math.max(pad, unit * m[3]);
    const width = right - left - primaryWidth - 16 - 2 * pad, height = bottom - top - 16 - 2 * pad;
    if (width <= 0 || height <= 0) return null;
    const x = v => left + primaryWidth + 4 + pad + width * v, y = v => bottom - 16 - pad - height * v;
    for (let i = 0; i <= 4; i++) {
      const a = x(i / 4), b = y(i / 4);
      path([[a, y(0)], [a, y(1)]], grid);
      path([[x(0), b], [x(1), b]], grid);
      label(chart.xTickLabels?.[i] ?? number.format(chart.xTicks[i]), a, bottom - 7, width / 4);
      label(chart.yTickLabels?.[i] ?? number.format(chart.yTicks[i]), left + primaryWidth, b, primaryWidth, "right");
    }
    ctx.globalAlpha = 0.8;
    series.forEach((s, i) => {
      for (const [a, b, c, d] of s.segments ?? []) path([[x(a), y(b)], [x(c), y(d)]], color(i), 1);
      for (const [index, a, b, radius] of s.markers ?? []) {
        dot(x(a), y(b), kind === "scatter" ? 2.5 : radius * unit, s.pc?.[index] ? "#" + s.pc[index] : color(i));
      }
    });
    dataLabels((a, b) => [x(a), y(1 - b)]);
  } else if (kind === "radar" && count) {
    const high = chart.radarTop ?? series.reduce((max, s) => s.v.reduce((m, v) => Math.max(m, v), max), 1);
    function point(i, fraction) {
      const angle = i * 2 * Math.PI / count;
      const r = size * 0.36 * fraction;
      return [cx + r * Math.sin(angle), cy - r * Math.cos(angle)];
    }
    for (let i = 0; i < count; i++) {
      path([[cx, cy], point(i, 1)], grid);
      label(cats[i] ?? "", ...point(i, 1.18), size / 4);
    }
    for (let j = 1; j <= 4; j++) path(Array.from({ length: count + 1 }, (_, i) => point(i, j / 4)), grid);
    series.forEach((s, i) => {
      const points = s.v.map((v, j) => point(j, Math.max(0, v) / high));
      if (points.length) path([...points, points[0]], color(i), 1.5);
    });
    dataLabels((x, y) => [cx + (x - 0.5) * size * 0.72, cy + (y - 0.5) * size * 0.72]);
  } else if (count) {
    const horizontal = kind === "bar";
    const bars = series.filter(s => ["bar", "column"].includes(s.k ?? kind));
    const stacked = chart.stacked && bars.length > 0;
    const positive = Array(count).fill(0), negative = Array(count).fill(0);
    let low = 0, high = 0;
    for (const s of series) s.v.forEach((v, i) => {
      const totals = v < 0 ? negative : positive;
      let end = v;
      if (stacked && bars.includes(s)) {
        totals[i] += v;
        end = totals[i];
      }
      low = Math.min(low, end);
      high = Math.max(high, end);
    });
    if (high === low) high++;
    positive.fill(0);
    negative.fill(0);
    left += horizontal ? 46 : primaryWidth + 2;
    if (chart.secondaryTicks?.length) right -= secondaryWidth + 4;
    bottom -= 15;
    const band = (horizontal ? bottom - top : right - left) / count;
    const pos = i => (horizontal ? top : left) + band * (i + 0.5);
    const value = v => horizontal ? left + (right - left) * (v - low) / (high - low) : bottom - (bottom - top) * (v - low) / (high - low);
    const at = t => horizontal ? left + (right - left) * t : bottom - (bottom - top) * t;
    for (let i = 0; i <= 4; i++) {
      const v = chart.yTicks?.[i] ?? low + (high - low) * i / 4, p = at(i / 4);
      const tick = (value, percent) => percent ? number.format(value * 100) + "%" : number.format(value);
      if (chart.secondaryTicks?.length) label(chart.secondaryTickLabels?.[i] ?? tick(chart.secondaryTicks[i], chart.secondaryPercentAxis), right + 3, p, secondaryWidth, "left");
      path(horizontal ? [[p, top], [p, bottom]] : [[left, p], [right, p]], grid);
      if (horizontal) label(chart.yTickLabels?.[i] ?? tick(v, chart.percentAxis), p, bottom + 8, 28);
      else label(chart.yTickLabels?.[i] ?? tick(v, chart.percentAxis), left - 3, p, primaryWidth, "right");
    }
    cats.slice(0, count).forEach((name, i) => {
      if (horizontal) label(name, left - 3, pos(i), 43, "right");
      else label(name, pos(i), bottom + 8, band);
    });
    for (const [index, s] of bars.entries()) {
      const seriesColor = color(series.indexOf(s));
      const width = band * 0.7 / (stacked ? 1 : bars.length);
      s.v.forEach((v, j) => {
        const totals = v < 0 ? negative : positive;
        const start = stacked ? totals[j] : 0;
        totals[j] += v;
        const a = pos(j) - band * 0.35 + (stacked ? 0 : width * index);
        const b = s.spans ? at(s.spans[j][0]) : value(start);
        const length = (s.spans ? at(s.spans[j][1]) : value(start + v)) - b;
        ctx.fillStyle = s.pc?.[j] ? "#" + s.pc[j] : seriesColor;
        if (horizontal) ctx.fillRect(b, a, length, width);
        else ctx.fillRect(a, b, width, length);
      });
    }
    for (const candle of chart.candles ?? []) {
      const x = pos(candle.index), width = band * candle.width, close = at(candle.close);
      path([[x, at(candle.high)], [x, at(candle.low)]], "#333", 1);
      if (candle.open == null || candle.open === candle.close) {
        path([[candle.open == null ? x : x - width / 2, close], [x + width / 2, close]], "#333", 1);
      } else {
        const open = at(candle.open);
        ctx.fillStyle = "#" + candle.fill;
        ctx.fillRect(x - width / 2, open, width, close - open);
        ctx.strokeRect(x - width / 2, open, width, close - open);
      }
    }
    series.forEach((s, i) => {
      if (bars.includes(s) || !s.v.length || (s.k ?? kind) === "stock") return;
      const points = s.v.map((v, j) => [pos(j), s.spans ? at(s.spans[j][1]) : value(v)]);
      if ((s.k ?? kind) === "area") {
        const lower = points.map(([x], j) => [x, s.spans ? at(s.spans[j][0]) : value(0)]);
        path([...points, ...lower.reverse()], null, 1, color(i) + "A6");
      } else {
        path(points, color(i), 1.5);
        for (const p of points) dot(...p, 2, color(i));
      }
    });
    const point = (category, value) => horizontal
      ? [at(value), top + category * (bottom - top)]
      : [left + category * (right - left), at(value)];
    for (const s of series) {
      for (const [a, b, c, d] of s.segments ?? []) path([point(a, b), point(c, d)], "#333", 1);
    }
    dataLabels((x, y) => [left + x * (right - left), top + y * (bottom - top)]);
  }
  const image = document.createElement("img");
  image.src = canvas.toDataURL();
  image.alt = decorative ? "" : alt || chart.title || names.join(", ");
  image.draggable = false;
  image.style.width = "100%";
  image.style.height = "100%";
  return image;
}
