const palette = ["4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47", "264478", "9E480E"];
const number = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 });

export function automaticTicks(maximum) {
  const rough = maximum / 5;
  if (!(rough > 0) || !Number.isFinite(rough)) return [0, 0.2, 0.4, 0.6, 0.8, 1];
  const magnitude = 10 ** Math.floor(Math.log10(rough));
  const step = [1, 2, 2.5, 5, 10].map(factor => factor * magnitude).find(value => value >= rough) ?? rough;
  const count = Math.ceil(maximum / step);
  if (!Number.isFinite(count * step)) return [0, maximum];
  return Array.from({ length: count + 1 }, (_, i) => i * step);
}

const pendingCharts = new WeakMap();

export async function loadChartPictures(root, pictureURL) {
  const pictures = new Map();
  for (const image of root.querySelectorAll("img[data-chart-pictures]")) {
    const pending = pendingCharts.get(image);
    if (!pending) continue;
    pendingCharts.delete(image);
    for (const id of pending.ids) {
      if (pictures.has(id)) continue;
      const url = await pictureURL(id);
      if (!url) continue;
      const marker = new Image();
      marker.src = url;
      try {
        await marker.decode();
        pictures.set(id, marker);
      } catch {
        pictures.set(id, null);
      }
    }
    const rendered = chartImage(pending.run, pictures);
    if (rendered) image.src = rendered.src;
    delete image.dataset.chartPictures;
  }
}

export function chartImage(run, pictures) {
  const { chart, w, h, alt, decorative } = run;
  const ids = new Set();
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
  const pointGradient = (s, index) => s.pg?.[index] ?? (s.pc?.[index] ? null : s.grad);
  function gradient(grad, x, y, width, height, stroke) {
    if (grad.path) {
      const [l, t, r, b] = grad.path;
      const cx = (1 + l - r) / 2, cy = (1 + t - b) / 2;
      const radius = Math.hypot(Math.max(cx, 1 - cx), Math.max(cy, 1 - cy));
      if (stroke) {
        const focusX = x + cx * width, focusY = y + cy * height;
        return ctx.createRadialGradient(focusX, focusY, 0, focusX, focusY, radius * Math.max(width, height));
      }
      ctx.translate(x, y);
      ctx.scale(width, height);
      return ctx.createRadialGradient(cx, cy, 0, cx, cy, radius);
    }
    const angle = grad.lin[0] * Math.PI / 180;
    let dx = Math.cos(angle), dy = Math.sin(angle);
    if (grad.lin[1]) { dx /= width; dy /= height; }
    const half = (Math.abs(dx) * width + Math.abs(dy) * height) / (2 * (dx * dx + dy * dy));
    const cx = x + width / 2, cy = y + height / 2;
    return ctx.createLinearGradient(cx - dx * half, cy - dy * half, cx + dx * half, cy + dy * half);
  }
  function paint(ink, grad, frame, stroke = false) {
    if (grad) {
      ctx.save();
      const [x, y, width, height] = frame;
      ink = gradient(grad, x, y, Math.max(0.01, width), Math.max(0.01, height), stroke);
      for (const [offset, hex, alpha] of grad.stops) {
        if (/^[0-9a-f]{6}$/i.test(hex)) ink.addColorStop(offset, "#" + hex + Math.round(alpha * 255).toString(16).padStart(2, "0"));
      }
    }
    if (stroke) {
      ctx.strokeStyle = ink;
      ctx.stroke();
    } else {
      ctx.fillStyle = ink;
      ctx.fill();
    }
    if (grad) ctx.restore();
  }
  function label(text, x, y, width, align = "center") {
    ctx.fillStyle = "#444";
    ctx.textAlign = align;
    ctx.textBaseline = "middle";
    ctx.fillText(text, x, y, Math.max(1, width));
  }
  function path(points, stroke, width = 0.5, fill, grad) {
    if (!points.length) return;
    ctx.beginPath();
    for (const [x, y] of points) ctx.lineTo(x, y);
    let frame;
    if (grad) {
      let [l, t] = points[0], r = l, b = t;
      for (const [x, y] of points) {
        l = Math.min(l, x); r = Math.max(r, x);
        t = Math.min(t, y); b = Math.max(b, y);
      }
      frame = [l, t, r - l, b - t];
    }
    if (fill) paint(fill, grad, frame);
    if (!stroke) return;
    ctx.lineWidth = width;
    paint(stroke, grad, frame, true);
  }
  function linePath(i, x, y) {
    const s = series[i];
    if (!s.linePath?.length) return;
    ctx.beginPath();
    for (const [a, b, c, d, e, f] of s.linePath) {
      if (c == null) ctx.moveTo(x(a), y(b));
      else ctx.bezierCurveTo(x(a), y(b), x(c), y(d), x(e), y(f));
    }
    ctx.lineWidth = 2;
    paint(color(i), s.grad, [x(0), y(1), x(1) - x(0), y(0) - y(1)], true);
  }
  function symbol(i, index, x, y) {
    const s = series[i], style = s.symbols?.[index] ?? s.symbol;
    if (style?.name === "none") return;
    const size = style?.size ?? 5, radius = size / 2;
    if (style?.picture) {
      const image = pictures?.get(style.picture);
      if (image) {
        ctx.drawImage(image, x - radius, y - radius, size, size);
        return;
      }
      if (!pictures) ids.add(style.picture);
    }
    const ink = s.pc?.[index] ? "#" + s.pc[index] : color(i);
    ctx.beginPath();
    if (style?.vertices.length) {
      for (const [a, b] of style.vertices) ctx.lineTo(x + a * radius, y + b * radius);
      ctx.closePath();
    } else ctx.arc(x, y, radius, 0, Math.PI * 2);
    if (!style?.hollow) {
      paint(style?.fill ? "#" + style.fill : ink, style?.fill ? null : pointGradient(s, index), [x - radius, y - radius, size, size]);
    }
    if (style?.stroke) {
      ctx.lineWidth = style.stroke;
      ctx.strokeStyle = style.outline ? "#" + style.outline : ink;
      ctx.stroke();
    }
  }
  function dot(x, y, radius, fill, grad) {
    ctx.beginPath();
    ctx.arc(x, y, radius, 0, Math.PI * 2);
    paint(fill, grad, [x - radius, y - radius, radius * 2, radius * 2]);
  }
  let left = 8, top = 8, right = w - 8, bottom = h - 8;
  top += chart.heading?.inset ?? 0;
  ctx.font = "8px sans-serif";
  const names = chart.surface?.ranges ?? (round ? cats : series.map(s => s.n));
  const layout = chart.legendLayout;
  if (layout) {
    if (legend === "l") left += layout.inset;
    else if (legend === "r" || legend === "tr") right -= layout.inset;
    else if (legend === "t") top += layout.inset;
    else bottom -= layout.inset;
  }
  if (chart.axisFrame) {
    const [x, y, width, height] = chart.axisFrame;
    left = x;
    top = y;
    right = x + width;
    bottom = y + height;
    for (const title of chart.axisTitles) {
      ctx.save();
      ctx.translate(title.x, title.y);
      ctx.rotate(title.rotation * Math.PI / 180);
      ctx.font = (title.bold ? "bold " : "") + title.size + "px sans-serif";
      ctx.fillStyle = "#" + title.color;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText(title.text, 0, 0, title.width);
      ctx.restore();
    }
  }
  const size = chart.outsideLabels ? Math.min((right - left) * 0.66, (bottom - top) * 0.86) : Math.min(right - left, bottom - top);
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
    for (const [text, px, py, dx, dy, mx = 0, my = 0, edgeX, edgeY, sx, sy, ink, weight] of chart.labels) {
      const lines = text.split(/[\r\n]+/).filter(Boolean).slice(0, 4);
      const width = Math.min(r - l, Math.ceil(Math.max(0, ...lines.map(line => ctx.measureText(line).width))) + 6);
      const height = lines.length * 10 + 2;
      const [x, y] = point(px, py);
      const a = Math.max(l, Math.min(r - width, (edgeX ? 0 : x + dx * (width / 2 + 2) - width / 2) + mx));
      const z = Math.max(t, Math.min(b - height, (edgeY ? 0 : y + dy * (height / 2 + 2) - height / 2) + my));
      if (weight) {
        const [u, v] = point(sx, sy);
        path([[u, v], [Math.max(a, Math.min(a + width, u)), Math.max(z, Math.min(z + height, v))]], "#" + ink, weight);
      }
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
      else path([...points, points[0]], ink, 0.4, ink, kind === "surface" ? null : series[mark[0]]?.grad);
    }
    for (const [x, y, text] of chart.surface.labels) label(text, ...point(x, y), 44);
  } else if (chart.pieFaces) {
    const split = chart.pieSplit;
    const aspect = split?.aspect ?? 1;
    const height = chart.outsideLabels ? size : Math.min((right - left) / aspect, bottom - top), width = height * aspect;
    const point = (x, y) => [cx + (x - 0.5) * width, cy + (y - 0.5) * height];
    const frame = [cx - width / 2, cy - height / 2, width, height];
    for (const [x, y, u, v] of split?.lines ?? []) path([point(x, y), point(u, v)], "#" + split.color, split.width);
    for (const face of chart.pieFaces) {
      const [ring, index, shade] = face;
      const ink = slice(index, ring);
      ctx.beginPath();
      ctx.moveTo(...point(face[3], face[4]));
      for (let i = 5; i < face.length; i += 2) ctx.lineTo(...point(face[i], face[i + 1]));
      ctx.closePath();
      paint(ink, shade ? null : pointGradient(series[ring], index), frame);
      if (shade) {
        paint(`rgba(0,0,0,${shade})`, face.length > 11 ? chart.pieShading : null, frame);
      } else {
        ctx.lineWidth = 1;
        ctx.strokeStyle = "white";
        ctx.stroke();
      }
    }
    dataLabels(point);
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
        paint(slice(i, ring), pointGradient(series[ring], i), [cx - radius, cy - radius, radius * 2, radius * 2]);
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
    for (const s of series) {
      for (const m of s.markers ?? []) pad = Math.max(pad, unit * m[3]);
      for (const style of [s.symbol, ...Object.values(s.symbols ?? {})]) {
        if (style && style.name !== "none") pad = Math.max(pad, (style.size + style.stroke) / 2);
      }
    }
    const width = right - left - primaryWidth - 16 - 2 * pad, height = bottom - top - 16 - 2 * pad;
    if (width <= 0 || height <= 0) return null;
    const x = v => left + primaryWidth + 4 + pad + width * v, y = v => bottom - 16 - pad - height * v;
    for (const [i, position] of chart.xTickPositions.entries()) {
      const a = x(position);
      path([[a, y(0)], [a, y(1)]], grid);
      label(chart.xTickLabels?.[i] ?? number.format(chart.xTicks[i]), a, bottom - 7, width / Math.max(1, chart.xTicks.length - 1));
    }
    for (const [i, position] of chart.yTickPositions.entries()) {
      const b = y(position);
      path([[x(0), b], [x(1), b]], grid);
      label(chart.yTickLabels?.[i] ?? number.format(chart.yTicks[i]), left + primaryWidth, b, primaryWidth, "right");
    }
    series.forEach((s, i) => {
      ctx.globalAlpha = kind === "scatter" ? 1 : 0.8;
      for (const [a, b, c, d] of s.segments ?? []) path([[x(a), y(b)], [x(c), y(d)]], color(i), 1);
      linePath(i, x, y);
      for (const [index, a, b, radius] of s.markers ?? []) {
        if (kind === "scatter") {
          symbol(i, index, x(a), y(b));
          continue;
        }
        const grad = pointGradient(s, index);
        ctx.globalAlpha = grad ? 1 : 0.8;
        dot(x(a), y(b), radius * unit, s.pc?.[index] ? "#" + s.pc[index] : color(i), grad);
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
      if (points.length && !s.hideLine) path([...points, points[0]], color(i), 1.5, null, s.grad);
      if (s.symbol) points.forEach((p, j) => symbol(i, j, ...p));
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
    const ticks = chart.yTicks?.length ? chart.yTicks : low < 0
      ? Array.from({ length: 5 }, (_, i) => low + (high - low) * i / 4) : automaticTicks(high);
    if (!chart.yTicks?.length) high = ticks.at(-1);
    if (high === low) high++;
    positive.fill(0);
    negative.fill(0);
    left += horizontal ? 46 : primaryWidth + 2;
    if (chart.secondaryTicks?.length) right -= secondaryWidth + 4;
    else if (chart.categoriesOnTicks) right -= Math.min(20, (right - left) / 8);
    bottom -= 15;
    const band = (horizontal ? bottom - top : right - left) / count;
    const pos = (i, offset = 0) => {
      const slot = chart.categoriesOnTicks && count > 1 ? i * count / (count - 1) : i + 0.5 + offset;
      return (horizontal ? top : left) + band * (chart.reversedCategories ? count - slot : slot);
    };
    const value = v => horizontal ? left + (right - left) * (v - low) / (high - low) : bottom - (bottom - top) * (v - low) / (high - low);
    const at = t => horizontal ? left + (right - left) * t : bottom - (bottom - top) * t;
    const tick = (value, percent) => percent ? number.format(value * 100) + "%" : number.format(value);
    for (const [i, fraction] of (chart.secondaryTickPositions ?? []).entries()) {
      label(chart.secondaryTickLabels?.[i] ?? tick(chart.secondaryTicks[i], chart.secondaryPercentAxis), right + 3, at(fraction), secondaryWidth, "left");
    }
    for (const [i, v] of ticks.entries()) {
      const p = at(chart.yTickPositions?.[i] ?? i / Math.max(1, ticks.length - 1));
      path(horizontal ? [[p, top], [p, bottom]] : [[left, p], [right, p]], grid);
      if (horizontal) label(chart.yTickLabels?.[i] ?? tick(v, chart.percentAxis), p, bottom + 8, 28);
      else label(chart.yTickLabels?.[i] ?? tick(v, chart.percentAxis), left - 3, p, primaryWidth, "right");
    }
    const interval = chart.categoryLabelInterval ?? 1;
    cats.slice(0, count).forEach((name, i) => {
      if (!interval || i % interval) return;
      if (horizontal) label(name, left - 3, pos(i), 43, "right");
      else label(name, pos(i), bottom + 8, band);
    });
    for (const [index, s] of bars.entries()) {
      const seriesColor = color(series.indexOf(s));
      const width = band * (s.barWidth ?? 0.7 / (stacked ? 1 : bars.length));
      const offset = s.barOffset ?? (stacked ? 0 : 0.7 * ((index + 0.5) / bars.length - 0.5));
      s.v.forEach((v, j) => {
        const totals = v < 0 ? negative : positive;
        const start = stacked ? totals[j] : 0;
        totals[j] += v;
        const a = pos(j, offset) - width / 2;
        const b = s.spans ? at(s.spans[j][0]) : value(start);
        const length = (s.spans ? at(s.spans[j][1]) : value(start + v)) - b;
        const startEdge = Math.min(b, b + length);
        const rect = horizontal ? [startEdge, a, Math.abs(length), width] : [a, startEdge, width, Math.abs(length)];
        ctx.beginPath();
        ctx.rect(...rect);
        paint(s.pc?.[j] ? "#" + s.pc[j] : seriesColor, pointGradient(s, j), rect);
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
        path([...points, ...lower.reverse()], null, 1, color(i) + "A6", s.grad);
      } else {
        if (s.linePath) linePath(i, t => left + (right - left) * t, at);
        else if (!s.hideLine) path(points, color(i), 1.5, null, s.grad);
        const missing = new Set(s.missing);
        points.forEach((p, j) => { if (!missing.has(j)) symbol(i, j, ...p); });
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
  if (layout) {
    ctx.globalAlpha = 1;
    ctx.font = "8px sans-serif";
    if (layout.fill) {
      ctx.fillStyle = "#" + layout.fill;
      ctx.fillRect(...layout.frame);
    }
    if (layout.border && layout.stroke > 0) {
      ctx.strokeStyle = "#" + layout.border;
      ctx.lineWidth = layout.stroke;
      ctx.strokeRect(...layout.frame);
    }
    for (const [i, x, y, width, size, colorHex, bold, italic, family] of layout.entries) {
      const ink = chart.surface ? "#" + chart.surface.colors[i] : round ? slice(i) : color(i);
      const grad = round ? pointGradient(series[0], i) : kind === "surface" ? null : series[i]?.grad;
      ctx.beginPath();
      const center = y + Math.max(11, Math.ceil(size * 1.4)) / 2;
      ctx.rect(x, center - 3.5, 7, 7);
      paint(ink, grad, [x, center - 3.5, 7, 7]);
      const face = family ? JSON.stringify(family) + ", sans-serif" : "sans-serif";
      ctx.font = (italic ? "italic " : "") + (bold ? "bold " : "") + size + "px " + face;
      ctx.textAlign = "left";
      ctx.textBaseline = "middle";
      ctx.fillStyle = "#" + colorHex;
      ctx.fillText(names[i], x + 10, center, Math.max(1, width - 10));
    }
  }
  if (chart.heading) {
    const { frame, lines, fill, border, stroke } = chart.heading;
    const [x, y, width, height] = frame;
    ctx.globalAlpha = 1;
    if (fill) {
      ctx.fillStyle = "#" + fill;
      ctx.fillRect(...frame);
    }
    if (border && stroke > 0) {
      ctx.strokeStyle = "#" + border;
      ctx.lineWidth = stroke;
      ctx.strokeRect(...frame);
    }
    let top = y + (height - lines.reduce((total, line) => total + line.advance, 0)) / 2;
    ctx.textAlign = "left";
    ctx.textBaseline = "alphabetic";
    for (const { runs, advance } of lines) {
      let length = 0, ascent = 0, descent = 0;
      const pieces = runs.map(([text, size, ink, bold, italic, family]) => {
        const face = family ? JSON.stringify(family) + ", sans-serif" : "sans-serif";
        ctx.font = (italic ? "italic " : "") + (bold ? "bold " : "") + size + "px " + face;
        const metrics = ctx.measureText(text);
        const offset = length;
        length += metrics.width;
        ascent = Math.max(ascent, metrics.fontBoundingBoxAscent ?? size * 0.9);
        descent = Math.max(descent, metrics.fontBoundingBoxDescent ?? size * 0.25);
        return { text, ink, font: ctx.font, offset };
      });
      ctx.save();
      ctx.translate(x + width / 2, top + (advance + ascent - descent) / 2);
      ctx.scale(Math.min(1, Math.max(1, width - 6) / Math.max(1, length)), 1);
      for (const piece of pieces) {
        ctx.font = piece.font;
        ctx.fillStyle = "#" + piece.ink;
        ctx.fillText(piece.text, piece.offset - length / 2, 0);
      }
      ctx.restore();
      top += advance;
    }
  }
  const image = document.createElement("img");
  image.src = canvas.toDataURL();
  if (ids.size) {
    image.dataset.chartPictures = "";
    pendingCharts.set(image, { run, ids });
  }
  image.alt = decorative ? "" : alt || [chart.title || names.join(", "), ...(chart.axisTitles ?? []).map(t => t.text)].filter(Boolean).join(", ");
  image.draggable = false;
  image.style.width = "100%";
  image.style.height = "100%";
  return image;
}
