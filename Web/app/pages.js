// The document laid out in pages, and edited in place: the web's counterpart
// of the Apple apps' page view and its text view.
//
// The engine renders the document as blocks (web/engine/swift WebRenderer):
// paragraphs of runs that each name the inline they came from, tables of
// cells of blocks, and kept blocks shown as they read. This draws them in one
// editable flow over a column of pages, moving each block, or each table row,
// that would cross the foot of a page to the top of the next, as Word lays
// out a page at a time. Headers, footers and page numbers are drawn on the
// pages behind the flow.
//
// The browser does the typing. What it changed is read back from the flow and
// sent to the engine as blocks: those it left alone as their IDs, the rest as
// runs that name the inlines they came from, which is how formatting, links,
// fields and tracked changes the page cannot show survive an edit.
//
// Places in the text are a paragraph's ID and a count of UTF-16 units into it,
// counting a tab, break or picture as one, a field as what it shows, and the
// list label not at all, as the engine counts them.

import { chartImage, loadChartPictures } from "./chart.js";
import { loadDocumentFonts } from "./fonts.js";
import { drawObject, outline } from "./drawing.js";
import { alignEquations, drawEquation, loadMathFont } from "./equation.js";

const PT = 96 / 72;
const PAGE_GAP = 24;
const SYNC_DELAY = 350;
const isApple = typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);

/** Every element a paragraph's text can be in, and what kind of run each is. */
const KIND = "data-k";

export class PageEditor extends EventTarget {
  /**
   * @param {HTMLElement} host
   * @param {import("./engine-client.js").EngineClient} engine
   * @param {{ t: (key: string, ...values: any[]) => string, language: string }} options
   */
  constructor(host, engine, { t, language }) {
    super();
    this.host = host;
    this.engine = engine;
    this.t = t;
    this.language = language;
    this.zoom = 1;
    this.doc = null;
    this.pageAnchors = new WeakMap();
    this.pictures = new Map(); // relationship ID → object URL
    this.dirty = new Set(); // top-level block elements the browser changed
    this.structureChanged = false;
    this.syncTimer = null;
    this.syncing = Promise.resolve();
    this.redrawPending = false; // a redraw put off while text was being typed
    this.redrawing = null;
    this.pendingEdits = 0;
    this.renderToken = 0;
    this.locked = 0;
    this.commandDepth = 0;
    this.commandWaiters = [];
    this.queuedInputs = [];
    this.draining = null;
    this.replaying = false;
    this.rendering = false;
    this.lastQueuedSelection = null;
    this.compositionAt = null;
    this.compositionBefore = null;
    this.compositionParagraph = null;
    this.pendingStyle = null; // run formatting for what is typed next, with nothing selected
    this.newStep = false;

    host.classList.add("ds-page-canvas", "pages");
    host.innerHTML = `
      <div class="pages__sizer">
        <div class="pages__column">
          <svg class="pages__filters" aria-hidden="true" width="0" height="0" style="position:absolute"></svg>
          <div class="pages__sheets" aria-hidden="true"></div>
          <div class="pages__flow ds-document-content" contenteditable="true" spellcheck="true" role="textbox" aria-multiline="true"></div>
        </div>
      </div>
      <style class="pages__styles"></style>`;
    this.sizer = host.querySelector(".pages__sizer");
    this.column = host.querySelector(".pages__column");
    this.filters = host.querySelector(".pages__filters");
    this.sheets = host.querySelector(".pages__sheets");
    this.flow = host.querySelector(".pages__flow");
    this.styleSheet = host.querySelector(".pages__styles");
    this.flow.setAttribute("aria-label", t("Web.Pages.Label"));

    try {
      document.execCommand("defaultParagraphSeparator", false, "p");
    } catch {
      // Older browsers make <div>s, which read back the same.
    }
    this.observer = new MutationObserver((records) => this.noteMutations(records));
    this.observer.observe(this.flow, { childList: true, subtree: true, characterData: true, attributes: false });
    this.bindInput();
    this.engine.addEventListener?.("commandstart", () => this.beginCommand());
    this.engine.addEventListener?.("commandend", () => this.endCommand());
    new ResizeObserver(() => this.paginate()).observe(this.host);
    document.addEventListener("selectionchange", () => {
      if (this.flow.contains(document.getSelection()?.anchorNode ?? null)) {
        this.noteSelectionChange();
        if (this.pendingStyle && !this.composing && this.pendingAt !== JSON.stringify(this.selection())) this.pendingStyle = null;
        this.dispatchEvent(new CustomEvent("selection"));
      }
    });
  }

  // MARK: - Drawing

  get isLocked() {
    return (this.locked ?? 0) > 0;
  }

  get hasPendingWork() {
    return Boolean(
      this.dirty.size > 0 ||
      this.structureChanged ||
      this.pendingEdits > 0 ||
      this.redrawPending ||
      this.redrawing ||
      (this.commandDepth ?? 0) > 0 ||
      this.draining ||
      this.queuedInputs?.length > 0
    );
  }

  applyEditable() {
    this.flow.contentEditable = String(!this.isLocked && this.engine.info?.allowsTyping !== false);
  }

  lock() {
    this.locked = (this.locked ?? 0) + 1;
    this.applyEditable();
  }

  unlock() {
    this.locked = Math.max(0, (this.locked ?? 0) - 1);
    this.applyEditable();
    this.flushQueuedInputs();
  }

  beginCommand() {
    this.commandDepth = (this.commandDepth ?? 0) + 1;
  }

  resolveCommandWaiters() {
    const waiters = this.commandWaiters?.splice(0) ?? [];
    for (const resolve of waiters) resolve();
  }

  waitForCommands() {
    if ((this.commandDepth ?? 0) === 0) return Promise.resolve();
    return new Promise((resolve) => (this.commandWaiters ??= []).push(resolve));
  }

  endCommand() {
    this.commandDepth = Math.max(0, (this.commandDepth ?? 0) - 1);
    if (this.commandDepth === 0) this.resolveCommandWaiters();
    this.flushQueuedInputs();
  }

  shouldQueueInput() {
    return !this.composing && !this.replaying && ((this.commandDepth ?? 0) > 0 || this.redrawPending || Boolean(this.draining) || (this.queuedInputs?.length ?? 0) > 0);
  }

  noteSelectionChange({ recordInitial = false, force = false } = {}) {
    if (!this.shouldQueueInput() || this.isLocked || this.replaying || this.rendering) return;
    const current = this.captureSelection();
    if (!current) return;
    const key = JSON.stringify(current);
    const queue = (this.queuedInputs ??= []);
    if (recordInitial && !queue.length) {
      this.lastQueuedSelection = key;
      queue.push({ type: "select", selection: current });
      return;
    }
    if (this.lastQueuedSelection == null && !force) {
      this.lastQueuedSelection = key;
      return;
    }
    if (key === this.lastQueuedSelection && !force) return;
    this.lastQueuedSelection = key;
    if (!queue.length) return;
    if (queue[queue.length - 1].type === "select") {
      queue[queue.length - 1].selection = current;
    } else {
      queue.push({ type: "select", selection: current });
    }
  }

  queueInput(item) {
    this.noteSelectionChange({ recordInitial: true });
    (this.queuedInputs ??= []).push(item);
  }

  enqueueCommand(fn) {
    return new Promise((resolve, reject) => {
      if (this.shouldQueueInput()) this.noteSelectionChange({ recordInitial: true });
      (this.queuedInputs ??= []).push({ type: "command", fn, resolve, reject });
      if (!this.draining && !this.redrawPending && !this.redrawing && (this.commandDepth ?? 0) === 0 && !this.composing) {
        this.scheduleDrain({ immediate: true });
      }
    });
  }

  scheduleDrain({ immediate = false, allowLocked = false } = {}) {
    if (this.draining) return this.draining;
    if (immediate) return this.drainQueue({ allowLocked });
    queueMicrotask(() => {
      if (!this.draining && this.queuedInputs?.length && !this.redrawPending && !this.redrawing && (this.commandDepth ?? 0) === 0 && !this.composing && (allowLocked || !this.isLocked)) {
        this.drainQueue({ allowLocked });
      }
    });
  }

  rejectQueuedCommands(error) {
    const remaining = this.queuedInputs?.splice(0) ?? [];
    for (const item of remaining) {
      if (item.type === "command") item.reject(error);
    }
    this.lastQueuedSelection = null;
  }

  drainQueue({ allowLocked = false } = {}) {
    if (this.draining) return this.draining;
    const work = (async () => {
      while (this.queuedInputs?.length) {
        if (this.engine.failure) {
          this.rejectQueuedCommands(this.engine.failure);
          return;
        }
        if (this.composing || (!allowLocked && this.isLocked)) return;
        if (this.redrawing) {
          await this.redrawing;
          continue;
        }
        if (this.redrawPending) {
          if (this.dirty.size || this.structureChanged || this.pendingEdits > 0) {
            await this.sync();
            continue;
          }
          await this.redrawWhenIdle();
          continue;
        }
        if (this.queuedInputs[0].type !== "command") {
          this.flushQueuedInputs({ allowLocked });
          continue;
        }
        const item = this.queuedInputs.shift();
        this.beginCommand();
        let failed = null;
        try {
          const result = await item.fn();
          item.resolve(result);
        } catch (error) {
          failed = error;
          item.reject(error);
        } finally {
          this.commandDepth = Math.max(0, (this.commandDepth ?? 0) - 1);
          if (this.commandDepth === 0) this.resolveCommandWaiters();
        }
        if (this.engine.failure) {
          this.rejectQueuedCommands(this.engine.failure);
          return;
        }
        if (!failed) {
          if (this.redrawing) {
            await this.redrawing.catch((error) => this.dispatchEvent(new CustomEvent("message", { detail: error.message })));
          } else if (this.redrawPending && !this.composing && !this.isBusy()) {
            await this.redrawWhenIdle().catch((error) => this.dispatchEvent(new CustomEvent("message", { detail: error.message })));
          }
        }
      }
      if (!this.shouldQueueInput()) this.lastQueuedSelection = null;
    })();
    this.draining = work;
    work.finally(() => {
      if (this.draining === work) this.draining = null;
      if (this.queuedInputs?.length && !this.composing && !this.redrawPending && !this.redrawing && (this.commandDepth ?? 0) === 0 && (allowLocked || !this.isLocked)) {
        this.scheduleDrain({ allowLocked });
      }
    });
    return work;
  }

  isBusy() {
    return Boolean(this.composing || this.dirty.size > 0 || this.structureChanged || this.pendingEdits > 0);
  }

  /** Draws the document again from the engine, keeping the selection where it was. */
  async refresh({ keepSelection = true } = {}) {
    if (keepSelection) {
      await this.redrawWhenIdle({ waitForFonts: true });
      return;
    }
    this.redrawPending = false;
    const token = ++this.renderToken;
    const doc = await this.engine.call("render", { shown: this.doc?.drawing });
    if (token !== this.renderToken) return;
    this.render(doc);
    const fonts = loadDocumentFonts(doc.runStyles);
    if (fonts) {
      await fonts;
      if (this.doc === doc) this.paginate();
    }
  }

  /** Draws again once nothing typed is waiting to be read, as drawing replaces what is on the page. */
  async redrawWhenIdle({ waitForFonts = false } = {}) {
    this.redrawPending = true;
    if (this.isBusy()) return;
    const token = ++this.renderToken;
    const work = (async () => {
      let doc;
      try {
        doc = await this.engine.call("render", { shown: this.doc?.drawing });
      } catch (error) {
        if (token === this.renderToken) this.redrawPending = false;
        throw error;
      }
      if (token !== this.renderToken || this.isBusy() || !this.redrawPending) return;
      this.noteSelectionChange();
      const selection = this.captureSelection();
      this.rendering = true;
      try {
        this.render(doc);
        for (const item of this.queuedInputs ?? []) {
          if (item.type === "composition") item.inDOM = false;
        }
        if (selection) this.select(selection.anchor, selection.focus);
        const after = this.captureSelection();
        this.lastQueuedSelection = after ? JSON.stringify(after) : null;
      } finally {
        this.rendering = false;
      }
      if (this.queuedInputs?.length) {
        this.flushQueuedInputs();
      } else if (!this.shouldQueueInput()) {
        this.lastQueuedSelection = null;
      }
      const fonts = loadDocumentFonts(doc.runStyles);
      if (fonts) {
        const finish = () => { if (this.doc === doc) this.paginate(); };
        if (waitForFonts) {
          await fonts;
          finish();
        } else {
          fonts.then(finish);
        }
      }
    })();
    this.redrawing = work;
    try {
      await work;
    } finally {
      if (this.redrawing === work) this.redrawing = null;
      if (this.queuedInputs?.length && !this.redrawPending && !this.composing && (this.commandDepth ?? 0) === 0 && !this.draining && !this.isLocked) {
        this.scheduleDrain();
      }
    }
  }

  render(doc) {
    this.redrawPending = false;
    for (const item of this.queuedInputs ?? []) {
      if (item.type === "composition") item.inDOM = false;
    }
    this.applyEditable();
    this.doc = doc;
    this.observer.disconnect();
    this.dirty.clear();
    this.structureChanged = false;
    this.pendingStyle = null;
    this.styleSheet.textContent = this.styles(doc);
    this.filters.replaceChildren();
    this.tiles = new Map();
    const fragment = document.createDocumentFragment();
    for (const block of doc.blocks) fragment.append(this.block(block));
    const anchors = [...fragment.querySelectorAll("[data-picture-order]")];
    anchors.sort((a, b) => Number(a.dataset.pictureOrder) - Number(b.dataset.pictureOrder));
    anchors.forEach((image, index) => { image.style.zIndex = String(index + 1); });
    this.flow.replaceChildren(fragment);
    if (this.flow.querySelector(".pages__equation math")) {
      loadMathFont().then(() => { if (this.doc === doc) this.paginate(); });
    }
    this.loadPictures();
    this.observer.observe(this.flow, { childList: true, subtree: true, characterData: true });
    this.paginate();
  }

  /** The run looks as CSS classes, `.r0`, `.r1`…, with their dark appearance under the app's theme. */
  styles(doc) {
    const light = [];
    const dark = [];
    doc.runStyles.forEach((look, index) => {
      const css = [];
      if (look.f) css.push(`font-family:${look.f}`);
      css.push(`font-size:${look.v ? look.z * 0.65 : look.z}pt`);
      if (look.features) {
        const features = Object.entries(look.features).filter(([tag]) => /^[a-z0-9]{4}$/.test(tag))
          .map(([tag, on]) => `"${tag}" ${on ? 1 : 0}`);
        if (features.length) css.push(`font-feature-settings:${features.join(",")}`);
      }
      if (look.kern !== undefined) css.push(`font-kerning:${look.kern ? "normal" : "none"}`);
      if (look.em) {
        const mark = { dot: "filled dot", comma: "filled sesame", circle: "open circle", underDot: "filled dot" }[look.em];
        if (typeof mark === "string") css.push(`text-emphasis-style:${mark}`);
        if (look.em === "underDot") css.push("text-emphasis-position:under right");
      }
      if (look.b) css.push("font-weight:700");
      if (look.i) css.push("font-style:italic");
      const lines = [];
      if (look.u) lines.push("underline");
      if (look.x) lines.push("line-through");
      if (lines.length) css.push(`text-decoration-line:${lines.join(" ")}`);
      if (look.u && ["double", "dotted", "dash", "wave", "thick"].some((kind) => look.u.toLowerCase().includes(kind))) {
        const kind = look.u.toLowerCase();
        css.push(`text-decoration-style:${kind.includes("double") ? "double" : kind.includes("dot") ? "dotted" : kind.includes("dash") ? "dashed" : kind.includes("wave") ? "wavy" : "solid"}`);
      }
      if (look.x === 2) css.push("text-decoration-style:double");
      if (look.v === "super") css.push("vertical-align:super");
      if (look.v === "sub") css.push("vertical-align:sub");
      if (look.pos) css.push(`position:relative;top:${-look.pos}pt`);
      if (look.caps) css.push("text-transform:uppercase"); // design-lint-allow: a document's own all caps is content
      if (look.sc) css.push("font-variant-caps:small-caps"); // design-lint-allow: content
      if (look.ls) css.push(`letter-spacing:${look.ls}pt`); // design-lint-allow: content
      const rgba = (hex, alpha) => "#" + hex + Math.round(255 * alpha).toString(16).padStart(2, "0");
      if (look.o) css.push("-webkit-text-stroke:0.75px currentColor;-webkit-text-fill-color:transparent");
      if (look.stroke && !look.stroke.grad) css.push(`-webkit-text-stroke:${look.stroke.w}pt ${rgba(look.stroke.c, look.stroke.a)}`);
      if (look.grad) {
        const stops = look.grad.stops.map(([position, hex, alpha]) => `${rgba(hex, alpha)} ${position * 100}%`);
        if (stops.length === 1) stops.push(stops[0]);
        const [l, t, r, b] = look.grad.path ?? [];
        const direction = look.grad.path
          ? `radial-gradient(ellipse at ${50 * (1 + l - r)}% ${50 * (1 + t - b)}%`
          : `linear-gradient(${90 + look.grad.lin[0]}deg`;
        css.push(`background-image:${direction},${stops.join(",")})`, "background-clip:text", "-webkit-text-fill-color:transparent");
      } else if (look.inkAlpha != null && !look.o) {
        css.push(`-webkit-text-fill-color:color-mix(in srgb, currentColor ${look.inkAlpha * 100}%, transparent)`);
      }
      const shadows = [look.glow, look.shadow].filter(Boolean).map(({ x, y, b, a, c }) =>
        `${x}pt ${y}pt ${b}pt ${rgba(c, a)}`);
      if (look.sh) shadows.push("1px 1px 1px color-mix(in srgb, currentColor 45%, transparent)");
      if (shadows.length) css.push(`text-shadow:${shadows.join(",")}`);
      if (look.c) css.push(`color:${look.c[0]}`);
      if (look.hl) css.push(`background-color:${look.hl[0]}`);
      if (look.sd) css.push(`background-color:${look.sd[0]}`);
      if (look.uc) css.push(`text-decoration-color:${look.uc[0]}`);
      light.push(`.pages .r${index}{${css.join(";")}}`);
      const marker = css.filter(rule => !rule.startsWith("position:") && !rule.startsWith("top:"));
      light.push(`.pages .rl${index}::before{${marker.join(";")}}`);
      const darkCSS = [];
      if (look.c) darkCSS.push(`color:${look.c[1]}`);
      if (look.hl) darkCSS.push(`background-color:${look.hl[1]}`);
      if (look.sd) darkCSS.push(`background-color:${look.sd[1]}`);
      if (look.uc) darkCSS.push(`text-decoration-color:${look.uc[1]}`);
      if (darkCSS.length) {
        dark.push(`.pages .r${index}{${darkCSS.join(";")}}`);
        dark.push(`.pages .rl${index}::before{${darkCSS.join(";")}}`);
      }
    });
    const darkRules = dark.join("\n");
    return `${light.join("\n")}
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) ${darkRules.replaceAll("\n", "\n:root:not([data-theme=\"light\"]) ")} }
${darkRules.split("\n").filter(Boolean).map((rule) => `:root[data-theme="dark"] ${rule}`).join("\n")}`;
  }

  /** A block's element. Top-level blocks are what the flow paginates. */
  block(block) {
    if (block.k === "t") return this.table(block);
    if (block.k === "x") {
      const kept = block.table ? this.table(block.table) : document.createElement("div");
      if (!block.table) kept.className = "pages__kept";
      kept.dataset.id = block.id;
      kept.setAttribute(KIND, "x");
      kept.contentEditable = "false";
      if (block.picture) kept.append(this.picture(block.picture));
      else if (!block.table) kept.textContent = block.t;
      return kept;
    }
    return this.paragraph(block);
  }

  shading(style, { bg, pattern }) {
    const fill = (theme) => {
      if (!pattern) return bg[theme];
      const key = pattern.cells + pattern.bg[theme] + pattern.fg[theme];
      if (this.tiles.has(key)) return this.tiles.get(key);
      const tile = document.createElement("canvas");
      tile.width = tile.height = 8;
      const context = tile.getContext("2d");
      context.fillStyle = pattern.bg[theme];
      context.fillRect(0, 0, 8, 8);
      context.fillStyle = pattern.fg[theme];
      for (let i = 0; i < 64; i++) {
        if (pattern.cells[i] === "1") context.fillRect(i % 8, Math.floor(i / 8), 1, 1);
      }
      const value = `url("${tile.toDataURL()}") repeat`;
      this.tiles.set(key, value);
      return value;
    };
    style.setProperty("--pages-shading", fill(0));
    style.setProperty("--pages-shading-dark", fill(1));
  }

  paragraph(block) {
    const p = document.createElement("p");
    p.className = "pages__p";
    p.dataset.id = block.id;
    if (block.st) p.dataset.st = block.st;
    if (block.h) p.dataset.h = String(block.h);
    if (block.m) p.dataset.m = block.m.join(",");
    if (block.sln) p.dataset.sln = "1";
    if (block.pb) p.dataset.pb = "1";
    if (block.renderedPage) p.dataset.renderedPage = String(block.renderedPage);
    if (block.kn) p.dataset.kn = "1";
    if (block.kl) p.dataset.kl = "1";
    if (block.wc === false) p.dataset.wc = "0";
    if (block.sb) p.dataset.sb = block.sb;
    const s = block.s ?? {};
    const style = p.style;
    if (s.hyphens) {
      style.hyphens = "auto";
      if (s.hz !== undefined) style.setProperty("hyphenate-limit-zone", `${s.hz}pt`);
      if (s.hl) style.setProperty("hyphenate-limit-lines", String(s.hl));
    }
    if (s.strict !== undefined) style.lineBreak = s.strict ? "strict" : "loose";
    if (s.spaceLatin !== undefined || s.spaceDigits !== undefined) {
      style.textAutospace = "no-autospace";
      if (s.spaceLatin || s.spaceDigits) p.dataset.autospace = s.spaceLatin && s.spaceDigits ? "both" : s.spaceLatin ? "latin" : "digits";
    }
    if (s.rtl) p.dir = "rtl";
    if (s.a) style.textAlign = s.a;
    if (block.mi) {
      p.dataset.inside = s.il ?? 0;
      p.dataset.outside = s.ir ?? 0;
    }
    if (s.il) style[s.rtl ? "paddingInlineEnd" : "paddingInlineStart"] = `${s.il}pt`;
    if (s.ir) style[s.rtl ? "paddingInlineStart" : "paddingInlineEnd"] = `${s.ir}pt`;
    if (s.fi && !s.li) style.textIndent = `${s.fi}pt`;
    style.paddingBlockStart = `${s.sb ?? 0}pt`;
    style.paddingBlockEnd = `${s.sa ?? 0}pt`;
    if (s.lm) style.lineHeight = String(Math.max(0.6, 1.15 * s.lm));
    if (s.le) style.lineHeight = `${s.le}pt`;
    if (s.ll) style.minHeight = `${s.ll}pt`;
    if (s.bg) {
      this.shading(style, s);
      p.classList.add("pages__p--shaded");
    }
    if (s.bd) {
      for (const [edge, side] of [["t", "Top"], ["l", "Left"], ["b", "Bottom"], ["r", "Right"]]) {
        const line = s.bd[edge];
        if (!line) continue;
        style[`border${side}`] = `${line.w}pt ${line.s} ${line.c[0]}`;
      }
    }
    if (s.tabs?.length) style.tabSize = `${Math.max(12, s.tabs[0].p - (s.il ?? 0))}pt`;
    if (block.l !== undefined) {
      p.dataset.l = block.l;
      if (block.bullet) {
        p.dataset.bullet = block.bullet.id;
        style.setProperty("--pages-bullet-width", `${block.bullet.w}pt`);
        style.setProperty("--pages-bullet-height", `${block.bullet.h}pt`);
      }
      p.classList.add("pages__p--listed", `rl${block.ls ?? 0}`);
      p.listLook = s;
      style.setProperty("--pages-label-x", `${Math.max(0, ((s.rtl ? s.ir : s.il) ?? 0) + (s.fi ?? 0))}pt`);
    }
    if (block.rev) p.classList.add(block.rev.k === "ins" ? "pages__mark-ins" : "pages__mark-del");
    let group, previous, tallest, fitted, fitKey;
    for (const run of block.r) {
      const line = !run.k || run.k === "tok" ? this.doc.runStyles[run.s]?.border : null;
      const key = line && [line.s, line.w, line.p, ...line.c].join("|");
      if (line && key !== previous) {
        group = document.createElement("span");
        group.className = "pages__character-border";
        group.style.borderStyle = line.s;
        group.style.borderWidth = `${line.w * (line.s === "double" ? 3 : 1)}pt`;
        group.style.padding = `${line.p}pt`;
        tallest = 0;
        group.style.setProperty("--pages-edge", line.c[0]);
        group.style.setProperty("--pages-edge-dark", line.c[1]);
        p.append(group);
      }
      if (line && this.doc.runStyles[run.s].z > tallest) {
        tallest = this.doc.runStyles[run.s].z;
        const reach = line.p + line.w * (line.s === "double" ? 3 : 1);
        group.style.lineHeight = `${tallest * 1.2 + 2 * reach + 1}pt`;
      }
      const parent = line ? group : p;
      const look = !run.k || run.k === "tok" ? this.doc.runStyles[run.s] : null;
      const id = look?.fitWidth && look.fitId != null ? `${look.fitId}:${look.fitWidth}` : null;
      if (look?.fitWidth || look?.scaleX) {
        if (!id || id !== fitKey || fitted.parentNode !== parent) {
          fitted = document.createElement("span");
          fitted.className = "pages__scaled-run";
          if (look.fitWidth) fitted.dataset.fitWidth = String(look.fitWidth);
          else {
            fitted.dataset.scaleX = String(look.scaleX);
            fitted.style.maxWidth = `${100 / look.scaleX}%`;
          }
          parent.append(fitted);
        }
        fitted.append(this.run(run, s.noCaps));
      } else parent.append(this.run(run, s.noCaps));
      fitKey = id;
      previous = key;
    }
    const last = block.r.at(-1);
    // An empty paragraph, or one ending in a line break, needs a break the caret can stand after.
    if (!block.r.length || last?.k === "br") p.append(placeholder());
    if (p.dataset.autospace) this.spaceScripts(p);
    return p;
  }

  spaceScripts(p) {
    for (const space of p.querySelectorAll(".pages__script-gap")) space.remove();
    p.normalize();
    const latin = p.dataset.autospace !== "digits";
    const digits = p.dataset.autospace !== "latin";
    const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
    const gaps = [];
    let east = false, narrow = false, previous;
    while (walker.nextNode()) {
      const node = walker.currentNode;
      if (previous && node.parentElement !== previous.parentElement && node.parentElement.previousSibling !== previous.parentElement) {
        east = narrow = false;
      }
      if (node.parentElement.closest("[data-k]")) {
        east = narrow = false;
        continue;
      }
      let offset = 0;
      for (const char of node.data) {
        if (!/\p{Mark}/u.test(char)) {
          const nextEast = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Bopomofo}]/u.test(char);
          const nextNarrow = (latin && /\p{Script=Latin}/u.test(char) && char.codePointAt(0) < 0xff00) || (digits && /[0-9]/.test(char));
          if (east && nextNarrow && !offset) gaps.push({ node: previous, offset: previous.length });
          else if ((east && nextNarrow) || (narrow && nextEast)) gaps.push({ node, offset });
          east = nextEast;
          narrow = nextNarrow;
        }
        offset += char.length;
      }
      previous = node;
    }
    for (const { node, offset } of gaps.reverse()) {
      const gap = document.createElement("span");
      gap.className = "pages__script-gap pages__placeholder";
      gap.contentEditable = "false";
      gap.setAttribute("aria-hidden", "true");
      gap.style.paddingInlineStart = "0.125em";
      if (offset === node.length) node.after(gap);
      else (offset ? node.splitText(offset) : node).before(gap);
    }
  }

  run(run, noCaps = false) {
    let element;
    switch (run.k) {
      case "tab":
        element = document.createElement("span");
        element.className = "pages__tab";
        element.textContent = "\t";
        break;
      case "br":
        element = document.createElement("br");
        break;
      case "page":
      case "col":
        element = document.createElement("span");
        element.className = "pages__break";
        element.contentEditable = "false";
        element.title = this.t(run.k === "page" ? "Insert.PageBreak" : "Insert.ColumnBreak");
        break;
      case "img":
        element = this.picture(run);
        if (run.fixedPage !== undefined) {
          this.pageAnchors.set(element, run);
          element.dataset.fixedPage = run.fixedPage;
          element.style.position = "absolute";
          element.style.maxWidth = "none";
          element.style.left = element.style.top = "0px";
          if (run.wrap === "behindText") element.style.zIndex = "-1";
        }
        break;
      case "tok":
        element = document.createElement("span");
        if (run.noteKey) element.dataset.noteKey = run.noteKey;
        if (run.note && run.group) element.dataset.noteGroup = run.group;
        element.className = run.note ? "pages__field pages__note" : run.eq ? "pages__field pages__equation" : "pages__field";
        element.contentEditable = "false";
        if (run.math) drawEquation(element, run);
        else if (run.rows) {
          element.classList.add("pages__combined");
          element.dataset.linear = run.t;
          element.dataset.open = run.brackets?.[0] ?? "";
          element.dataset.close = run.brackets?.[1] ?? "";
          const lines = document.createElement("span");
          for (const row of run.rows) {
            const line = document.createElement("span");
            for (const piece of row) {
              const part = document.createElement("span");
              part.className = `r${piece.s}`;
              part.style.fontSize = `${this.doc.runStyles[piece.s].z / 2}pt`;
              part.textContent = piece.t;
              line.append(part);
            }
            lines.append(line);
          }
          element.append(lines);
        } else if (run.ruby) {
          const ruby = document.createElement("ruby");
          const rt = document.createElement("rt");
          rt.className = `r${run.ruby.s}`;
          rt.textContent = run.ruby.t;
          ruby.style.rubyAlign = ({ left: "start", distributeLetter: "space-between", distributeSpace: "space-around" })[run.ruby.align] ?? "center";
          if (run.ruby.align === "right") rt.style.textAlign = "right";
          ruby.append(run.t, rt);
          element.dataset.linear = run.t;
          element.append(ruby);
        } else if (run.pc) {
          // Its runs, each in its own formatting; read back whole, by its text.
          const row = run.rotatedCompression === undefined ? element : document.createElement("span");
          if (row !== element) {
            element.classList.add("pages__rotated");
            element.dataset.compress = run.rotatedCompression ? "1" : "0";
            element.append(row);
          }
          for (const piece of run.pc) {
            const part = document.createElement("span");
            part.className = `r${piece.s}`;
            part.textContent = piece.t;
            row.append(part);
          }
        } else {
          element.textContent = run.t;
        }
        break;
      default:
        element = document.createElement("span");
        if (noCaps && run.t) {
          for (const part of run.t.split(/(\p{L}[\p{L}\p{M}]*)/u)) {
            if (part === part.toUpperCase() && part !== part.toLowerCase()) {
              const word = document.createElement("span");
              word.style.hyphens = "manual";
              word.textContent = part;
              element.append(word);
            } else if (part) element.append(part);
          }
        } else element.textContent = run.t ?? "";
    }
    if (run.k) element.setAttribute(KIND, run.k);
    if (run.r !== undefined) element.dataset.r = String(run.r);
    if (run.m) element.dataset.m = run.m.join(",");
    if (run.s !== undefined && run.k !== "br") element.classList.add(`r${run.s}`);
    const effects = this.doc.runStyles[run.s];
    if ((effects?.stroke?.grad || effects?.reflection) && !run.k) element.dataset.effects = String(run.s);
    if (run.href) {
      element.classList.add("pages__link");
      element.dataset.href = run.href;
      element.title = run.href;
    }
    if (run.rev) {
      element.classList.add(run.rev.k === "ins" ? "pages__ins" : "pages__del");
      element.style.setProperty("--pages-reviewer", reviewerColor(run.rev.a));
      element.title = `${run.rev.a}`;
    }
    return element;
  }

  wrapPicture(image, run) {
    if (run.fixedPage === undefined && run.wrap && ["square", "tight", "through", "topAndBottom"].includes(run.wrap)) {
      image.classList.add(run.align === "right" ? "pages__picture--right" : run.align === "center" ? "pages__picture--centre" : "pages__picture--left");
    }
  }

  picture(run) {
    if (run.obj) {
      const box = document.createElement("span");
      box.className = "pages__object";
      if (run.decorative) box.setAttribute("aria-hidden", "true");
      box.contentEditable = "false";
      box.style.width = `${run.w}pt`;
      box.style.height = `${run.h}pt`;
      this.wrapPicture(box, run);
      if (!run.chart && drawObject(box, run)) return box;
      if (run.fill) {
        box.style.setProperty("--pages-object-fill", run.fill[0]);
        box.style.setProperty("--pages-object-fill-dark", run.fill[1]);
      }
      const chart = run.chart && chartImage(run);
      if (chart) box.append(chart);
      else box.textContent = run.text ?? "";
      return box;
    }
    const image = document.createElement("img");
    image.className = "pages__picture";
    image.draggable = false;
    image.alt = run.alt ?? "";
    image.style.width = `${run.w}pt`;
    image.style.height = `${run.h}pt`;
    image.dataset.picture = run.id;
    if (run.svg) image.dataset.svg = run.svg;
    if (run.matrix?.length === 20) {
      const filter = document.createElementNS(this.filters.namespaceURI, "filter");
      filter.id = "picture-" + crypto.randomUUID();
      filter.setAttribute("color-interpolation-filters", "sRGB");
      const matrix = document.createElementNS(this.filters.namespaceURI, "feColorMatrix");
      matrix.setAttribute("values", run.matrix.join(" "));
      filter.append(matrix);
      this.filters.append(filter);
      image.style.filter = `url(#${filter.id})`;
    }
    if (run.order !== undefined) {
      image.style.position = "relative";
      image.dataset.pictureOrder = String(run.order);
    }
    const turns = [];
    if (run.rot && run.w > 0 && run.h > 0) {
      const angle = run.rot * Math.PI / 180;
      const c = Math.abs(Math.cos(angle));
      const s = Math.abs(Math.sin(angle));
      const fit = Math.min(run.w / (run.w * c + run.h * s), run.h / (run.w * s + run.h * c));
      turns.push(`rotate(${run.rot}deg) scale(${fit})`);
    }
    if (run.fh || run.fv) turns.push(`scale(${run.fh ? -1 : 1}, ${run.fv ? -1 : 1})`);
    const frame = run.frameStyle;
    const decorated = frame || run.softEdge;
    const orientation = decorated ? turns.splice(0).join(" ") : "";
    if (run.crop) {
      const [left, top, right, bottom] = run.crop;
      const width = 1 - left - right;
      const height = 1 - top - bottom;
      if (width > 0 && height > 0) {
        image.style.clipPath = `inset(${top * 100}% ${right * 100}% ${bottom * 100}% ${left * 100}%)`;
        turns.push(`scale(${1 / width}, ${1 / height}) translate(${(right - left) * 50}%, ${(bottom - top) * 50}%)`);
      }
    }
    if (turns.length) image.style.transform = turns.join(" ");
    this.wrapPicture(image, run);
    const url = this.pictures.get(run.svg ?? run.id);
    if (url) image.src = url;
    if (!decorated) return image;
    const wrapper = document.createElement("span");
    wrapper.className = image.className;
    wrapper.contentEditable = "false";
    wrapper.style.display = "inline-block";
    wrapper.style.width = image.style.width;
    wrapper.style.height = image.style.height;
    wrapper.style.position = "relative";
    if (run.order !== undefined) {
      wrapper.dataset.pictureOrder = String(run.order);
      delete image.dataset.pictureOrder;
    }
    image.className = "pages__picture";
    image.style.width = "100%";
    image.style.height = "100%";
    image.style.display = "block";
    const layer = document.createElement("span");
    layer.style.cssText = "position:absolute;inset:0;overflow:hidden";
    layer.style.transform = orientation;
    layer.append(image);
    const color = (hex, alpha = 1) => "#" + hex + Math.round(255 * alpha).toString(16).padStart(2, "0");
    if (frame?.outline || (frame?.g && frame.g !== "rect")) {
      const clip = document.createElementNS(this.filters.namespaceURI, "clipPath");
      clip.id = "mask-" + crypto.randomUUID();
      clip.setAttribute("clipPathUnits", "objectBoundingBox");
      clip.append(outline(frame, 1, 1));
      this.filters.append(clip);
      layer.style.clipPath = `url(#${clip.id})`;
      if (frame.line) {
        const border = document.createElementNS(this.filters.namespaceURI, "svg");
        border.style.cssText = "position:absolute;inset:0;width:100%;height:100%;pointer-events:none";
        border.setAttribute("viewBox", `0 0 ${run.w} ${run.h}`);
        const path = outline(frame, run.w, run.h);
        path.setAttribute("fill", "none");
        path.setAttribute("stroke", color(frame.line, frame.la));
        path.setAttribute("stroke-width", 2 * frame.lw);
        if (frame.dash) path.setAttribute("stroke-dasharray", frame.dash.map(n => n * frame.lw).join(" "));
        border.append(path);
        layer.append(border);
      }
    } else if (frame?.line) {
      const border = document.createElement("span");
      border.style.cssText = "position:absolute;inset:0;pointer-events:none";
      border.style.border = `${frame.lw}pt ${frame.dash ? "dashed" : "solid"} ${color(frame.line, frame.la)}`;
      layer.append(border);
    }
    if (run.softEdge) {
      const edge = run.softEdge + "pt";
      const stops = `transparent, black ${edge}, black calc(100% - ${edge}), transparent`;
      layer.style.maskImage = `linear-gradient(to right, ${stops}), linear-gradient(to bottom, ${stops})`;
      layer.style.maskComposite = "intersect";
    }
    if (frame?.shadow) {
      const { x, y, b, c, a, t } = frame.shadow;
      const angle = t ? (run.rot ?? 0) * Math.PI / 180 : 0;
      const dx = x * Math.cos(angle) - y * Math.sin(angle);
      const dy = x * Math.sin(angle) + y * Math.cos(angle);
      wrapper.style.filter = `drop-shadow(${dx}pt ${dy}pt ${b / 2}pt ${color(c, a)})`;
    }
    wrapper.append(layer);
    return wrapper;
  }

  /** Asks the engine for the bytes of pictures not loaded yet, and shows them. */
  async loadPictures(root = this.flow) {
    const bullets = new Map();
    for (const p of root.querySelectorAll("p[data-bullet]")) {
      const id = p.dataset.bullet;
      if (!bullets.has(id)) bullets.set(id, await this.pictureURL(id, true));
      if (!bullets.get(id)) continue;
      p.style.setProperty("--pages-bullet-image", `url("${bullets.get(id)}")`);
      p.classList.add("pages__p--picture-bullet");
    }
    if (bullets.size) this.fitLabels(root);
    if (root.querySelector("img[data-chart-pictures]")) await loadChartPictures(root, id => this.pictureURL(id));
    for (const image of root.querySelectorAll("img[data-picture]:not([src])")) {
      for (const id of new Set([image.dataset.svg, image.dataset.picture])) {
        if (!id) continue;
        const url = await this.pictureURL(id);
        if (!url) continue;
        image.src = url;
        break;
      }
      if (!image.hasAttribute("src")) image.classList.add("pages__picture--missing");
    }
  }

  async pictureURL(id, validate = false) {
    if (this.pictures.has(id)) return this.pictures.get(id);
    let url;
    try {
      const { result, payload } = await this.engine.call("media", { id });
      if (!["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp", "image/svg+xml"].includes(result.mime)) return;
      url = URL.createObjectURL(new Blob([payload], { type: result.mime }));
      if (validate || result.mime === "image/svg+xml") {
        const probe = new Image();
        probe.src = url;
        await probe.decode();
      }
      this.pictures.set(id, url);
      return url;
    } catch {
      if (url) URL.revokeObjectURL(url);
    }
  }

  table(block) {
    const table = document.createElement("table");
    table.className = "pages__table";
    table.dataset.id = block.id;
    table.style.width = `${block.w.reduce((sum, width) => sum + width, 0)}pt`;
    if (block.rtl) table.dir = "rtl";
    if (block.autoFit) table.dataset.autoFit = "1";
    if (block.pageX != null) table.dataset.pageX = block.pageX;
    if (block.position) table.dataset.position = JSON.stringify(block.position);
    table.setAttribute(KIND, "t");
    if (block.b) table.classList.add("pages__table--bordered");
    if (block.a) table.dataset.align = block.a;
    if (block.in) table.dataset.indent = block.in;
    if (block.bc) {
      table.style.setProperty("--pages-table-border", block.bc[0]);
      table.style.setProperty("--pages-table-border-dark", block.bc[1]);
    }
    const columns = document.createElement("colgroup");
    for (const width of block.w) {
      const column = document.createElement("col");
      column.style.width = `${width}pt`;
      column.dataset.points = String(width);
      columns.append(column);
    }
    table.append(columns);
    const body = document.createElement("tbody");
    const starts = block.rows.map((row) => {
      let column = 0;
      return row.c.map((cell) => {
        const start = column;
        column += cell.span ?? 1;
        return start;
      });
    });
    block.rows.forEach((row, rowIndex) => {
      const tr = document.createElement("tr");
      tr.dataset.id = row.id;
      if (row.keepRows) tr.dataset.keepRows = row.keepRows;
      if (row.keepGroup) tr.dataset.keepGroup = row.keepGroup;
      if (row.cantSplit || row.h || row.hx) tr.dataset.keepWhole = "1";
      if (row.hd) tr.dataset.header = "1";
      const gap = Math.max(0, Math.min(row.gap ?? 0, row.hx ?? Infinity, ...block.w.map(width => width - 1)));
      if (row.h) tr.style.height = `${row.h}pt`;
      if (row.hx) tr.style.height = `${row.hx}pt`;
      row.c.forEach((cell, cellIndex) => {
        if (cell.vm === "c") return;
        const td = document.createElement("td");
        td.dataset.id = cell.id;
        let exactHeight = row.hx;
        if (cell.rowSpan > 1) {
          td.rowSpan = cell.rowSpan;
          const merged = block.rows.slice(rowIndex, rowIndex + cell.rowSpan);
          exactHeight = merged.every(r => r.hx) ? merged.reduce((sum, r) => sum + r.hx, 0) : undefined;
        }
        if (block.rtl) td.dir = "ltr";
        if (block.autoFit && !cell.fit && !cell.dir) {
          td.dataset.column = starts[rowIndex][cellIndex];
          td.dataset.padding = String((cell.pad?.[1] ?? 0) + (cell.pad?.[3] ?? 0) + gap);
        }
        if (cell.dir) {
          td.style.writingMode = "vertical-rl";
          if (cell.dir === "up") td.style.transform = "rotate(180deg)";
        }
        if (!cell.dir && (cell.fit || cell.nowrap)) {
          td.dataset.lineMode = cell.fit ? "fit" : "nowrap";
          td.style.overflow = "hidden";
        }
        const box = gap ? document.createElement("div") : td;
        if (gap) {
          td.style.padding = `${gap / 2}pt`;
          td.style.height = "1px";
          td.style.border = "none";
          box.className = "pages__cell-exact";
          box.style.boxSizing = "border-box";
          box.style.height = exactHeight ? `${exactHeight - gap}pt` : "100%";
          td.append(box);
        }
        if (cell.pad) box.style.padding = cell.pad.map((n) => `${n}pt`).join(" ");
        if (cell.va) td.style.verticalAlign = cell.va === "center" ? "middle" : cell.va;
        if (cell.bd) {
          for (const [edge, side] of [["t", "Top"], ["l", "Left"], ["b", "Bottom"], ["r", "Right"]]) {
            const line = cell.bd[edge];
            box.style[`border${side}`] = line ? `${line.w}pt ${line.s} light-dark(${line.c[0]}, ${line.c[1]})` : "none";
          }
        }
        if (cell.span > 1) td.colSpan = cell.span;
        if (cell.bg) {
          this.shading(box.style, cell);
          box.classList.add("pages__cell--shaded");
        }
        // An exact row is that tall whatever its cells hold, as a table row on its own is not.
        const holder = exactHeight && !gap ? document.createElement("div") : box;
        if (exactHeight && !gap) {
          holder.className = "pages__cell-exact";
          const verticalPadding = (cell.pad?.[0] ?? 0) + (cell.pad?.[2] ?? 0);
          const edges = ((cell.bd?.t?.w ?? 0) + (cell.bd?.b?.w ?? 0)) / 2;
          holder.style.height = `${Math.max(0, exactHeight - verticalPadding - edges)}pt`;
          td.append(holder);
        }
        if (holder !== td) {
          if (cell.va === "center") holder.style.justifyContent = "safe center";
          if (cell.va === "bottom") holder.style.justifyContent = "safe flex-end";
        }
        for (const inner of cell.b) holder.append(this.block(inner));
        if (!cell.b.length) holder.append(this.paragraph({ id: "", r: [] }));
        tr.append(td);
      });
      body.append(tr);
    });
    table.append(body);
    return table;
  }

  // MARK: - Pages

  paginate() {
    if (!this.doc) return;
    cancelAnimationFrame(this.paginateFrame);
    this.paginateFrame = requestAnimationFrame(() => this.layoutPages());
  }

  renumberNotes(pages) {
    if (!this.doc.noteSeries || !Object.keys(this.doc.noteSeries).length) return false;
    const counters = new Map();
    let changed = false;
    const top = this.column.getBoundingClientRect().top;
    for (const mark of this.flow.querySelectorAll("[data-note-group]")) {
      const group = mark.dataset.noteGroup;
      const y = (mark.getBoundingClientRect().top - top) / this.zoom;
      const page = pages.findLastIndex(page => page.top <= y);
      const key = `${page}:${group}`;
      const index = counters.get(key) ?? 0;
      counters.set(key, index + 1);
      const label = this.doc.noteSeries[group]?.[index];
      if (label !== undefined && mark.textContent !== label) {
        mark.textContent = label;
        changed = true;
      }
    }
    return changed;
  }

  placeNotes(pages, sections, newPage) {
    if (!this.doc.notes || !Object.keys(this.doc.notes).length) return [];
    const origin = this.column.getBoundingClientRect().top;
    const seen = new Set();
    const notes = [];
    for (const mark of this.flow.querySelectorAll("[data-note-key]")) {
      const key = mark.dataset.noteKey;
      const text = this.doc.notes[key];
      if (seen.has(key) || text === undefined) continue;
      seen.add(key);
      const kind = key.split(":")[0];
      const y = (mark.getBoundingClientRect().top - origin) / this.zoom;
      let page = Math.max(0, pages.findLastIndex(p => p.top <= y));
      const section = Number(mark.closest("[data-section-index]")?.dataset.sectionIndex ?? pages[page].section);
      const position = sections[section]?.[kind + "Position"];
      if (kind === "endnote") {
        page = position === "sectEnd" ? Math.max(page, sections[section].lastPage ?? page) : pages.length - 1;
      }
      notes.push({ page, kind, text, label: mark.textContent, beneath: kind === "endnote" || position === "beneathText" });
    }
    let index = 0;
    const reserves = [];
    for (const note of notes.sort((a, b) => a.page - b.page || Number(a.kind === "endnote") - Number(b.kind === "endnote"))) {
      index = Math.max(index, note.page);
      let text = note.text;
      let first = true;
      do {
        if (!pages[index]) newPage();
        const page = pages[index];
        const setup = sections[page.section];
        const limit = Math.max(40, (page.height - setup.top - setup.bottom) * 0.6);
        if (!page.notes) {
          const continued = index > note.page;
          const separator = this.doc.noteSeparators?.[note.kind + (continued ? "Continued" : "")];
          const box = document.createElement("div");
          box.className = "pages__notes";
          box.style.width = `${page.width - page.left - page.right}px`;
          box.style.left = `${page.left}px`;
          const rule = document.createElement("div");
          rule.className = "pages__note-separator";
          if (separator?.rule !== false) rule.style.borderTop = "0.5pt solid currentColor";
          if (!continued && !separator?.text) rule.style.width = "33%";
          rule.textContent = separator?.text ?? "";
          box.append(rule);
          this.sheets.append(box);
          page.notes = box;
          page.beneath = true;
        }
        const box = page.notes;
        const line = document.createElement("div");
        if (first) {
          const label = document.createElement("sup");
          label.textContent = note.label;
          line.append(label, " ");
        }
        const body = document.createTextNode(text);
        line.append(body);
        box.append(line);
        if (box.offsetHeight > limit && box.childElementCount > 2) {
          line.remove();
          index++;
          continue;
        }
        if (box.offsetHeight > limit && text.length > 1) {
          let low = 0, high = text.length;
          while (low + 1 < high) {
            const mid = Math.floor((low + high) / 2);
            body.data = text.slice(0, mid);
            if (box.offsetHeight <= limit) low = mid;
            else high = mid;
          }
          const space = text.lastIndexOf(" ", low - 1);
          let cut = space > low / 2 ? space + 1 : Math.max(1, low);
          if (text.charCodeAt(cut) >= 0xdc00 && text.charCodeAt(cut) <= 0xdfff) cut++;
          body.data = text.slice(0, cut);
          text = text.slice(cut);
        } else text = "";
        page.beneath &&= note.beneath;
        reserves[index] = box.offsetHeight;
        first = false;
        if (text) index++;
      } while (text || first);
    }
    return reserves;
  }

  fitLabels(root) {
    const items = root.querySelectorAll("p[data-l]");
    if (!items.length) return;
    const measure = document.createElement("canvas").getContext("2d");
    const positions = [];
    for (const p of items) {
      const look = p.listLook;
      if (!look?.suffix || !p.dataset.l) continue;
      const css = getComputedStyle(p, "::before");
      measure.font = `${css.fontStyle} ${css.fontWeight} ${css.fontSize} ${css.fontFamily}`;
      const width = (p.classList.contains("pages__p--picture-bullet")
        ? parseFloat(css.width) : measure.measureText(p.dataset.l).width) / PT;
      const align = look.labelAlign === "center" ? 0.5 : Number(look.labelAlign === "right");
      const indent = (look.rtl ? look.ir : look.il) ?? 0;
      const start = Math.max(0, indent + (look.fi ?? 0)) - width * align;
      const end = start + width;
      let text = end;
      if (look.suffix === "space") text += measure.measureText(" ").width / PT;
      if (look.suffix === "tab") {
        const interval = look.tabInterval ?? 36;
        text = indent;
        if (end > indent - 0.5) {
          text = (Math.floor((end + 0.5) / interval) + 1) * interval;
          for (const stop of look.tabs ?? []) if (stop.p > end + 0.5) text = Math.min(text, stop.p);
        }
      }
      positions.push({ p, start, shift: text - indent });
    }
    for (const { p, start, shift } of positions) {
      p.style.setProperty("--pages-label-x", `${start}pt`);
      p.style.textIndent = `${shift}pt`;
    }
  }

  fitColumns(table, available) {
    const cols = [...table.querySelectorAll(":scope > colgroup > col")];
    if (!cols.length) return;
    const widths = cols.map(col => Number(col.dataset.points) * PT);
    const minima = widths.map(() => PT);
    const measures = [];
    for (const row of table.rows) {
      for (const cell of row.cells) {
        if (cell.dataset.column === undefined) continue;
        for (const p of cell.querySelectorAll(":scope > p, :scope > .pages__cell-exact > p")) {
          p.style.width = "min-content";
          p.style.overflowWrap = "normal";
          measures.push({ p, cell });
        }
      }
    }
    for (const { p, cell } of measures) {
      const start = Number(cell.dataset.column);
      const share = (p.offsetWidth + PT * (Number(cell.dataset.padding) + 1)) / cell.colSpan;
      for (let i = start; i < Math.min(cols.length, start + cell.colSpan); i++) minima[i] = Math.max(minima[i], share);
    }
    for (const { p } of measures) {
      p.style.width = "";
      p.style.overflowWrap = "";
    }
    const sum = values => values.reduce((a, b) => a + b, 0);
    const required = sum(minima);
    const target = Math.min(available, Math.max(required, sum(widths)));
    const spare = widths.map((width, i) => Math.max(0, width - minima[i]));
    const total = sum(spare);
    table.style.width = `${target}px`;
    cols.forEach((col, i) => {
      const width = required >= target ? minima[i] * target / required : minima[i] + spare[i] * (target - required) / total;
      col.style.width = `${width}px`;
    });
  }

  fitCells(root) {
    const rotated = [...root.querySelectorAll(".pages__rotated")];
    const sizes = rotated.map(span => {
      const style = getComputedStyle(span.parentElement);
      const row = span.firstElementChild;
      return { width: row.offsetWidth, height: row.offsetHeight, vertical: style.writingMode.startsWith("vertical"),
        upwards: style.rotate === "180deg" };
    });
    rotated.forEach((span, i) => {
      const { width, height, vertical, upwards } = sizes[i];
      if (!width || !height) return;
      const target = span.dataset.compress === "1" ? Math.min(width, height) : width;
      span.style.width = (vertical ? target : height) + "px";
      span.style.height = (vertical ? height : target) + "px";
      const angle = vertical ? (upwards ? 180 : 0) : -90;
      span.firstElementChild.style.transform = `translate(-50%, -50%) rotate(${angle}deg) scaleX(${target / width})`;
    });
    const spans = [...root.querySelectorAll(".pages__scaled-run")];
    const widths = spans.map(span => parseFloat(getComputedStyle(span).width));
    spans.forEach((span, i) => {
      const width = widths[i];
      if (!(width > 0)) {
        span.style.marginInlineEnd = "";
        span.style.transform = "";
        return;
      }
      const target = span.dataset.fitWidth ? Number(span.dataset.fitWidth) * PT : width * Number(span.dataset.scaleX);
      span.style.transform = `scaleX(${target / width})`;
      span.style.marginInlineEnd = `${target - width}px`;
    });
    const paragraphs = [...root.querySelectorAll('td[data-line-mode="fit"] > p, td[data-line-mode="fit"] > .pages__cell-exact > p')];
    for (const p of paragraphs) {
      p.style.width = "";
      p.style.transform = "";
    }
    const metrics = paragraphs.map((p) => [p.clientWidth, p.scrollWidth]);
    paragraphs.forEach((p, i) => {
      const [width, natural] = metrics[i];
      if (width > 0 && natural > width) {
        p.style.width = `${natural}px`;
        p.style.transformOrigin = "left center";
        p.style.transform = `scaleX(${width / natural})`;
      }
    });
  }

  layoutPages(notePass = 0, reserved = []) {
    const doc = this.doc;
    if (!doc) return;
    const sections = doc.sections.map((section) => ({
      ...section,
      width: section.w * PT, height: section.h * PT,
      top: section.mt * PT, bottom: section.mb * PT, left: section.ml * PT, right: section.mr * PT,
    }));
    const widest = Math.max(...sections.map((section) => section.width));
    this.column.style.width = `${widest}px`;
    this.column.style.transform = this.zoom === 1 ? "" : `scale(${this.zoom})`;

    const active = document.getSelection();
    const respace = this.composing ? [] : this.flow.querySelectorAll("[data-respace]");
    const selected = (respace.length || sections.some(s => s.columns?.length || s.mirror)) && active?.rangeCount
      && this.flow.contains(active.anchorNode) && this.flow.contains(active.focusNode)
      ? this.selection() : null;
    this.observer.disconnect();
    // Undo the last layout's pushes, then measure every block as it falls with none.
    for (const spacer of this.flow.querySelectorAll(".pages__spacer")) spacer.remove();
    for (const p of respace) {
      delete p.dataset.respace;
      this.spaceScripts(p);
    }
    const blocks = [...this.flow.children];
    let sectionIndex = 0;
    for (const element of blocks) {
      const section = sections[Math.min(sectionIndex, sections.length - 1)];
      if (element.dataset.flowBefore !== undefined) {
        element.style.paddingBlockStart = element.dataset.flowBefore;
        delete element.dataset.flowBefore;
      }
      element.style.marginTop = "";
      element.style.marginBottom = "";
      element.style.translate = "";
      for (const run of element.querySelectorAll(":scope > [data-shifted]")) {
        if (run.fragmentOf && run.previousSibling === run.fragmentOf && !run.children.length) {
          run.fragmentOf.append(...run.childNodes);
          run.fragmentOf.normalize();
          run.remove();
          continue;
        }
        run.style.position = run.style.left = run.style.top = "";
        delete run.dataset.shifted;
      }
      for (const br of element.querySelectorAll(':scope > [data-k="col"]')) {
        br.style.display = br.previousSibling && br.nextSibling ? "block" : "";
      }
      const start = (widest - section.width) / 2 + section.left;
      const width = section.columns?.length ? section.columns[0].w * PT : section.width - section.left - section.right;
      if (element.tagName === "TABLE") {
        if (element.dataset.position) {
          element.style.position = element.style.top = element.style.left = element.style.rotate = "";
          for (const row of element.rows) row.style.transform = "";
        }
        if (element.dataset.autoFit && !notePass) {
          const available = section.columns?.length ? Math.min(...section.columns.map(c => c.w)) * PT : width;
          this.fitColumns(element, element.dataset.pageX === undefined ? available : element.offsetWidth);
        }
        element.style.marginLeft = `${start}px`;
      } else {
        element.style.marginLeft = `${start}px`;
        const vertical = section.td && element.tagName === "P";
        element.style.writingMode = !vertical ? "" : section.td === "tbLrV" || section.td === "btLr" ? "vertical-lr" : "vertical-rl";
        element.style.textOrientation = vertical && section.td.endsWith("V") ? "upright" : "";
        element.style.rotate = vertical && section.td === "btLr" ? "180deg" : "";
        element.style.width = vertical ? "max-content" : `${width}px`;
        element.style.height = vertical ? `${Math.max(1, section.height - section.top - section.bottom)}px` : "";
        element.style.columnWidth = element.style.columnGap = element.style.columnFill = "";
      }
      if (element.dataset.sb) sectionIndex++;
    }
    this.fitLabels(this.flow);
    this.fitCells(this.flow);
    alignEquations(this.flow, this.zoom);
    const heightOf = element => element.getBoundingClientRect().height / this.zoom;
    const heights = blocks.map(heightOf);
    const rowHeights = new Map();
    for (const element of blocks) {
      if (element.tagName === "TABLE") rowHeights.set(element, [...element.rows].map(heightOf));
    }

    const pages = [];
    let section = 0;
    let column = 0, across = 0;
    const positioned = [];
    const anchored = [...this.flow.querySelectorAll("[data-fixed-page]")].filter(node => this.pageAnchors.has(node));
    const wrapping = new Map();
    for (const node of anchored) {
      const run = this.pageAnchors.get(node);
      if (["inFrontOfText", "behindText"].includes(run.wrap)) continue;
      if (!wrapping.has(run.fixedPage)) wrapping.set(run.fixedPage, []);
      wrapping.get(run.fixedPage).push(run);
    }
    const newPage = () => {
      column = across = 0;
      const index = Math.min(section, sections.length - 1);
      const setup = sections[index];
      const top = pages.length ? pages.at(-1).top + pages.at(-1).height + PAGE_GAP : 0;
      const mirrored = setup.mirror && pages.length % 2 === 1;
      const left = mirrored ? setup.right : setup.left;
      const right = mirrored ? setup.left : setup.right;
      pages.push({ top, height: setup.height, width: setup.width, section: index, left, right });
      return { top: top + setup.top, bottom: top + setup.height - setup.bottom - (reserved[pages.length - 1] ?? 0) };
    };
    // Everything is in the column's coordinates: a block's push is how far
    // below where it would fall its page lets it start.
    let area = newPage();
    const flowTop = area.top;
    let cursor = flowTop; // where the last block ended
    const headings = [];
    let pendingColumn = false;
    let shiftedColumns = false;
    blocks.forEach((element, index) => {
      const setup = sections[Math.min(section, sections.length - 1)];
      const columnX = () => (setup.columns?.[column]?.x ?? 0) * PT;
      let top = Math.max(cursor, area.top);
      const startPage = () => {
        area = newPage();
        top = area.top;
      };
      const advance = () => {
        if (column + 1 < (setup.columns?.length ?? 1)) {
          column++;
          across = 0;
          top = area.top;
        } else startPage();
      };
      if (pendingColumn) advance();
      pendingColumn = false;
      const nearSavedBreak = Number(element.dataset.renderedPage) === pages.length && !(setup.columns?.length > 1)
        && area.bottom - top <= Math.min(72 * PT, (area.bottom - area.top) * 0.1);
      if ((element.dataset.pb === "1" || nearSavedBreak) && (top > area.top || column)) startPage();
      const runs = element.tagName === "P" ? [...element.childNodes].filter((child) => !child.classList?.contains("pages__placeholder")) : [];
      let leading = 0;
      while (leading + 1 < runs.length) {
        const kind = runs[leading].getAttribute?.(KIND);
        if (kind === "page") startPage();
        else if (kind === "col") advance();
        else break;
        leading++;
      }
      const vertical = setup.td && element.tagName === "P";
      let height = heights[index];
      const measure = () => {
        if (vertical || !setup.columns?.length || element.tagName === "TABLE") return;
        const width = setup.columns[column].w * PT;
        if (Math.abs(parseFloat(element.style.width) - width) > 0.01) {
          element.style.width = `${width}px`;
          height = heightOf(element);
        }
      };
      measure();
      const align = () => {
        const mirror = setup.mirror && pages.length % 2 === 0 ? setup.right - setup.left : 0;
        element.style.marginLeft = `${parseFloat(element.style.marginLeft) + mirror + columnX()}px`;
        element.style.marginTop = `${top - cursor}px`;
      };
      let paragraphPage;
      const page = pages.at(-1);
      const left = (widest - setup.width) / 2 + page.left + columnX();
      const availableWidth = setup.columns?.[column]?.w * PT || setup.width - page.left - page.right;
      if (element.dataset.position && !setup.td && height <= area.bottom - area.top) {
        const anchor = JSON.parse(element.dataset.position);
        const width = element.getBoundingClientRect().width / this.zoom;
        const [above, below, before, after] = anchor.gaps.map(value => value * PT);
        const pageX = anchor.horizontal === "page";
        const originX = pageX ? (widest - setup.width) / 2 : left;
        const roomX = (pageX ? setup.width : availableWidth) - width;
        const even = pages.length % 2 === 0;
        const right = anchor.xSpec === "right" || anchor.xSpec === (even ? "inside" : "outside");
        const x = originX + (right ? roomX : anchor.xSpec === "center" ? roomX / 2
          : ["left", "inside", "outside"].includes(anchor.xSpec) ? 0 : anchor.x * PT);
        const originY = anchor.vertical === "page" ? page.top : anchor.vertical === "margin" ? area.top : top;
        const roomY = (anchor.vertical === "page" ? page.top + page.height : area.bottom) - originY - height;
        let y = originY + (anchor.ySpec === "bottom" ? roomY : anchor.ySpec === "center" ? roomY / 2
          : anchor.ySpec === "top" ? 0 : anchor.y * PT);
        for (const prior of positioned) {
          if (prior.page !== page || (prior.overlap && anchor.overlap)) continue;
          if (x < prior.right && x + width > prior.left && y < prior.bottom && y + height > prior.top) y = prior.bottom;
        }
        if (y >= page.top && y + height <= page.top + page.height && x >= 0 && x + width <= widest + 0.5) {
          element.style.position = "absolute";
          element.style.marginLeft = "0";
          element.style.left = x + "px";
          element.style.top = (y - flowTop) + "px";
          element.dataset.sectionIndex = String(page.section);
          element.dataset.pageIndex = String(pages.length - 1);
          if (anchor.rotation) element.style.rotate = `${anchor.rotation}deg`;
          const angle = (anchor.rotation ?? 0) * Math.PI / 180;
          const dx = (Math.abs(Math.cos(angle)) * width + Math.abs(Math.sin(angle)) * height - width) / 2;
          const dy = (Math.abs(Math.cos(angle)) * height + Math.abs(Math.sin(angle)) * width - height) / 2;
          positioned.push({ page, top: y - dy - above, bottom: y + height + dy + below,
            left: x - dx - before, right: x + width + dx + after, overlap: anchor.overlap });
          page.textBottom = Math.max(page.textBottom ?? 0, y + height + dy + below - page.top);
          setup.lastPage = pages.length - 1;
          return;
        }
      }
      if (vertical) {
        const available = () => Math.max(1, setup.columns?.[column]?.w * PT || setup.width - setup.left - setup.right);
        const pageHeight = () => Math.max(1, area.bottom - area.top);
        if (Math.abs(height - pageHeight()) > 0.5) element.style.height = `${pageHeight()}px`;
        const breadth = element.getBoundingClientRect().width / this.zoom;
        if (across && across + breadth > available() + 0.5) advance();
        else if (!across && top > area.top + 0.5) advance();
        top = area.top;
        const width = Math.min(breadth, available());
        const offset = element.style.writingMode === "vertical-lr" ? across : available() - across - width;
        align();
        element.style.marginLeft = `${parseFloat(element.style.marginLeft) + offset}px`;
        across += width;
        cursor = area.bottom;
        if (breadth > width + 0.5) {
          element.style.width = `${width}px`;
          element.style.columnWidth = `${pageHeight()}px`;
          element.style.columnFill = "auto";
          element.style.columnGap = `${setup.height + PAGE_GAP - pageHeight()}px`;
          const count = Math.ceil((element.scrollHeight - pageHeight() - 0.5) / (setup.height + PAGE_GAP));
          for (let page = 0; page < count; page++) area = newPage();
          across = width;
          cursor = top + height;
        }
      } else if (element.tagName === "TABLE") {
        across = 0;
        const rows = [...element.rows];
        const measured = rowHeights.get(element);
        const required = index => {
          const count = Number(rows[index]?.dataset.keepRows ?? 1);
          const kept = Number(rows[index]?.dataset.keepGroup ?? 1);
          const height = measured[index] ?? 0;
          if (kept > 1) {
            const group = measured.slice(index, index + kept).reduce((sum, h) => sum + h, 0);
            if (group <= area.bottom - area.top - (index >= headers ? headerHeight : 0)) return group;
          }
          if (count < 2) return height;
          const group = measured.slice(index, index + count).reduce((sum, h) => sum + h, 0);
          return group <= area.bottom - area.top ? group : height;
        };
        const canFlow = row => !(setup.columns?.length > 1) && !setup.mirror && [...row.cells].every(cell =>
          cell.rowSpan === 1 && !cell.style.writingMode && getComputedStyle(cell).verticalAlign === "top"
          && [...cell.children].every(child => child.tagName === "P"
            || (child.tagName === "TABLE" && heightOf(child) <= area.bottom - area.top)));
        const canStart = (row, y) => row && !row.dataset.keepWhole && !row.dataset.header && !row.dataset.keepRows
          && canFlow(row) && [...row.cells].every(cell => {
            if (cell.querySelector("p[data-kn], p[data-kl]")) return false;
            const p = cell.firstElementChild;
            if (!p) return true;
            const room = area.bottom - y - (p.getBoundingClientRect().top - cell.getBoundingClientRect().top) / this.zoom
              - parseFloat(getComputedStyle(cell).paddingBottom);
            return heightOf(p) <= room + 0.5 || (p.tagName === "P" && this.paragraphLines(p)?.canStart(room));
          });
        const headers = Math.max(0, rows.findIndex(row => !row.dataset.header));
        const headerHeight = measured.slice(0, headers).reduce((sum, height) => sum + height, 0);
        const group = headerHeight + required(headers);
        const firstHeight = headers && group <= area.bottom - area.top ? Math.max(group, required(0)) : required(0);
        if (top + firstHeight > area.bottom + 0.5 && top > area.top && (firstHeight > measured[0] || !canStart(rows[0], top))) advance();
        align();
        const tableWidth = element.offsetWidth;
        const indent = Number(element.dataset.indent ?? 0) * PT;
        const offset = () => {
          if (element.dataset.pageX !== undefined) return Number(element.dataset.pageX) * PT;
          const width = setup.columns?.length ? setup.columns[column].w * PT : setup.width - setup.left - setup.right;
          const room = Math.max(0, width - tableWidth);
          return element.dataset.align === "center" ? room / 2
            : element.dataset.align === "right" ? Math.max(0, room - indent) : indent;
        };
        element.style.marginLeft = `${parseFloat(element.style.marginLeft) + offset()}px`;
        const firstPage = pages.at(-1);
        const rowLeft = () => pages.at(-1).left + columnX() + offset();
        const firstLeft = rowLeft();
        const frame = height - measured.reduce((sum, rowHeight) => sum + rowHeight, 0);
        const repeatHeader = (index, needed) => {
          if (!headers || index < headers || headerHeight + needed > area.bottom - area.top + 0.5) return area.top;
          const page = pages.at(-1);
          (page.tableHeaders ??= []).push({
            element, rows: rows.slice(0, headers), top: area.top - page.top, left: rowLeft(),
          });
          return area.top + headerHeight;
        };
        let rowY = top;
        let shiftY = 0;
        measured.forEach((rowHeight, rowIndex) => {
          const needed = required(rowIndex);
          const overflow = rowY + needed > area.bottom + 0.5 && rowY > area.top
            && (needed > rowHeight || !canStart(rows[rowIndex], rowY));
          if (overflow && setup.columns?.length > 1) {
            const previous = pages.at(-1);
            previous.split = true;
            previous.textBottom = Math.max(previous.textBottom ?? 0, rowY - previous.top);
            advance();
            if (previous !== pages.at(-1)) top = repeatHeader(rowIndex, required(rowIndex));
            shiftY += top - rowY;
            rowY = top;
            pages.at(-1).split = true;
          } else if (overflow) {
            area = newPage();
            const start = repeatHeader(rowIndex, required(rowIndex));
            const spacer = document.createElement("tr");
            spacer.className = "pages__spacer";
            spacer.contentEditable = "false";
            spacer.setAttribute("aria-hidden", "true");
            const cell = document.createElement("td");
            cell.colSpan = Math.max(1, element.querySelector("colgroup")?.children.length ?? 1);
            cell.style.height = `${start - rowY}px`;
            spacer.append(cell);
            rows[rowIndex].before(spacer);
            rowY = start;
          }
          const row = rows[rowIndex];
          if (rowY + rowHeight > area.bottom + 0.5 && canFlow(row)) {
            const areas = [area];
            const nextArea = index => {
              if (!areas[index]) {
                pages.at(-1).split = true;
                area = newPage();
                pages.at(-1).split = true;
                areas.push({ ...area, top: repeatHeader(rowIndex, 14 * PT) });
              }
              return areas[index];
            };
            for (const cell of row.cells) this.paginateCell(cell, rowY, nextArea);
            rowHeight = heightOf(row);
          }
          const shiftX = rowLeft() - firstLeft;
          rows[rowIndex].style.transform = shiftX || shiftY ? `translate(${shiftX}px, ${shiftY}px)` : "";
          rowY += rowHeight;
        });
        if (shiftY) element.style.marginBottom = `${shiftY}px`;
        cursor = rowY + Math.max(0, frame);
        if (firstPage !== pages.at(-1)) {
          firstPage.split = true;
          pages.at(-1).split = true;
        }
      } else {
        const flowToNext = () => {
          advance();
          measure();
          if (element.tagName === "P" && parseFloat(element.style.paddingBlockStart) > 0) {
            element.dataset.flowBefore = element.style.paddingBlockStart;
            element.style.paddingBlockStart = "0pt";
            height = heightOf(element);
          }
        };
        const obstacles = positioned.filter(rect => rect.page === page && rect.bottom > top && rect.top < top + height
          && rect.right > left && rect.left < left + availableWidth);
        let wrapped = false;
        if (wrapping.size && element.tagName === "P" && !setup.columns?.length && !setup.td && !obstacles.length) {
          const origin = top;
          const startPageIndex = pages.length - 1;
          const bands = [];
          let spacers = [];
          while (area.bottom - area.top > 1) {
            const current = pages.at(-1);
            for (const run of wrapping.get(pages.length - 1) ?? []) {
              const [above, below, before, after] = run.wd;
              const start = current.top + (run.fy - above) * PT - origin;
              const end = current.top + (run.fy + run.h + below) * PT - origin;
              const left = (run.fx - before) * PT - current.left;
              const right = availableWidth + current.left - (run.fx + run.w + after) * PT;
              if (end <= 0 || (start >= height && !wrapped) || left >= availableWidth || right >= availableWidth) continue;
              const full = run.wrap === "topAndBottom" || Math.max(left, right) < 24;
              bands.push({ start: Math.max(0, start), end,
                left: full ? availableWidth : left < right ? availableWidth - right : 0,
                right: full ? availableWidth : left >= right ? availableWidth - left : 0 });
            }
            if (!bands.length) break;
            for (const spacer of spacers) spacer.remove();
            spacers = this.wrapBands(element, bands, availableWidth);
            const previous = height;
            height = heightOf(element);
            if (origin + height <= area.bottom + 0.5) break;
            if (!wrapped && origin > area.top + 0.5) {
              for (const spacer of spacers) spacer.remove();
              height = heightOf(element);
              break;
            }
            if (wrapped && (height <= previous || height - previous >= setup.height + PAGE_GAP)) break;
            wrapped = true;
            current.split = true;
            const gap = area.bottom - origin;
            advance();
            pages.at(-1).split = true;
            bands.push({ start: gap, end: area.top - origin, left: availableWidth, right: availableWidth });
          }
          if (wrapped) paragraphPage = startPageIndex;
          top = origin;
        }
        if (obstacles.length && element.tagName === "P") {
          const start = Math.min(...obstacles.map(r => r.left));
          const end = Math.max(...obstacles.map(r => r.right));
          const bottom = Math.max(...obstacles.map(r => r.bottom));
          const gap = Math.max(0, Math.min(...obstacles.map(r => r.top)) - top);
          const side = start - left > left + availableWidth - end ? "right" : "left";
          const width = side === "right" ? left + availableWidth - start : end - left;
          if (availableWidth - width < 24) top = bottom;
          else {
            const spacer = document.createElement("span");
            spacer.className = "pages__spacer pages__placeholder";
            spacer.contentEditable = "false";
            spacer.setAttribute("aria-hidden", "true");
            spacer.style.cssFloat = side;
            spacer.style.width = width + "px";
            spacer.style.shapeOutside = "inset(" + gap + "px 0 0)";
            spacer.style.height = (bottom - top) + "px";
            element.prepend(spacer);
            height = heightOf(element);
            spacer.style.height = Math.min(height, bottom - top) + "px";
            if (top + height > area.bottom && top > area.top) {
              spacer.remove();
              height = heightOf(element);
              flowToNext();
            }
          }
        }
        const firstBreak = runs.find((run) => run.style?.display === "block" && run.getAttribute(KIND) === "col");
        const next = blocks[index + 1];
        if (element.dataset.kn && next?.tagName === "P" && !next.dataset.pb && !element.dataset.sb
          && !obstacles.length && top > area.top && top + height + heights[index + 1] > area.bottom) {
          const following = next.dataset.kl ? null : this.paragraphLines(next);
          const required = height + (following
            ? following.padding + following.edges[next.dataset.wc === "0" ? 1 : 2] : heights[index + 1]);
          if (required <= area.bottom - area.top && top + required > area.bottom + 0.5) {
            flowToNext();
          }
        }
        const overflow = top + height > area.bottom + 0.5;
        const oversized = height > area.bottom - area.top;
        const offsetRuns = setup.columns?.length || (setup.mirror && setup.left !== setup.right);
        const split = !wrapped && overflow && element.tagName === "P" && !firstBreak
          && !obstacles.length && (oversized || (!element.dataset.kn && !element.dataset.kl))
          && (!offsetRuns || (setup.columns?.every(c => c.w === setup.columns[0].w) !== false
            && runs.every(run => run.tagName === "SPAN" && !run.hasAttribute(KIND) && !run.children.length)));
        let layout = split ? this.paragraphLines(element) : null;
        if (top + (firstBreak?.offsetTop ?? height) > area.bottom + 0.5 && top > area.top
          && !layout?.canStart(area.bottom - top)) {
          flowToNext();
          if (layout) layout = this.paragraphLines(element);
        }
        align();
        if (element.dataset.inside !== undefined) {
          const { inside, outside } = element.dataset;
          const even = pages.length % 2 === 0;
          element.style.paddingLeft = `${even ? outside : inside}pt`;
          element.style.paddingRight = `${even ? inside : outside}pt`;
        }
        paragraphPage ??= pages.length - 1;
        const origin = top;
        const initialX = columnX() + pages.at(-1).left;
        let shift = 0;
        if (layout && top + height > area.bottom + 0.5) {
          const shifts = [];
          const spacers = document.createDocumentFragment();
          let start = top + layout.padding;
          let from = 0;
          while (from < layout.count) {
            const room = area.bottom - start;
            const end = layout.breakAt(from, room);
            if (end <= from || end === layout.count) break;
            const current = pages.at(-1);
            const boundary = layout.edges[end] - layout.edges[from];
            current.split = true;
            current.textBottom = Math.max(current.textBottom ?? 0, start + boundary - current.top);
            advance();
            pages.at(-1).split = true;
            if (offsetRuns) {
              const y = layout.padding + layout.edges[end];
              shift = top - origin - y;
              shifts.push({ y, dx: columnX() + pages.at(-1).left - initialX, dy: shift });
            } else {
              // Exclude the page gap without splitting text nodes or changing selection offsets.
              spacers.append(this.lineSpacer(top - start, Math.min(room, boundary + 1)));
            }
            start = top;
            from = end;
          }
          if (shifts.length) {
            this.shiftColumnRuns(element, shifts);
            shiftedColumns = true;
            element.style.marginBottom = `${shift}px`;
          } else if (spacers.childNodes.length) {
            element.prepend(spacers);
            height = heightOf(element);
          }
        }
        if (firstBreak) {
          for (const run of runs.slice(leading)) {
            if (run.getAttribute?.(KIND) === "col") {
              if (run === runs.at(-1)) break;
              advance();
              const offset = (run.getBoundingClientRect().top - element.getBoundingClientRect().top) / this.zoom;
              shift = top - origin - offset;
            } else if (run.style && !this.pageAnchors.has(run) && (shift || top !== origin || columnX() + pages.at(-1).left !== initialX)) {
              run.dataset.shifted = "1";
              run.style.position = "relative";
              run.style.top = `${shift}px`;
              run.style.left = `${columnX() + pages.at(-1).left - initialX}px`;
            }
          }
          element.style.marginBottom = `${shift}px`;
        }
        cursor = origin + height + shift;
      }
      const current = pages.at(-1);
      if (!vertical && sections[current.section].va) {
        (current.blocks ??= []).push(element);
        current.free = area.bottom - cursor;
      }
      current.textBottom = Math.max(current.textBottom ?? 0, cursor - current.top);
      setup.lastPage = pages.length - 1;
      element.dataset.sectionIndex = String(Math.min(section, sections.length - 1));
      element.dataset.pageIndex = String(paragraphPage ?? pages.length - 1);
      if (element.dataset.h && element.dataset.l) {
        headings.push({ page: paragraphPage ?? pages.length - 1, level: Number(element.dataset.h), number: element.dataset.l.trim().replace(/[.):]+$/, "") });
      }
      // An indivisible oversized block can still extend past the page.
      while (cursor > area.bottom + 0.5) area = newPage();
      // A page break ending a paragraph, or a section that starts a new page, moves what follows on.
      const endsInBreak = runs.at(-1)?.getAttribute?.(KIND) === "page";
      if (element.dataset.sb) {
        section++;
        column = 0;
        if ((element.dataset.sb !== "continuous" || setup.td !== sections[section]?.td) && index < blocks.length - 1) area = newPage();
        else if (setup.columns || sections[section]?.columns) area.top = current.textBottom + current.top;
      } else if (runs.at(-1)?.getAttribute?.(KIND) === "col") {
        pendingColumn = true;
      } else if (endsInBreak && index < blocks.length - 1) {
        area = newPage();
      }
    });
    for (const page of pages) {
      if (page.split || !page.blocks || page.free <= 0) continue;
      const mode = sections[page.section].va;
      page.blocks.forEach((block, index) => {
        const ratio = mode === "both" ? index / Math.max(1, page.blocks.length - 1) : mode === "center" ? 0.5 : 1;
        block.style.translate = `0 ${ratio * page.free}px`;
      });
    }
    this.flow.style.top = `${flowTop}px`;
    this.flow.style.minHeight = `${Math.max(0, pages.at(-1).top + pages.at(-1).height - (sections[pages.at(-1).section].bottom) - flowTop)}px`;

    if (selected) {
      const moved = (node, offset, original) => {
        const current = node && this.position(node, offset);
        return current?.o !== original.o || current?.p !== original.p;
      };
      if (respace.length || moved(active.anchorNode, active.anchorOffset, selected.anchor)
        || moved(active.focusNode, active.focusOffset, selected.focus)) {
        this.select(selected.anchor, selected.focus);
      }
    }
    const changed = this.renumberNotes(pages);
    const measured = this.placeNotes(pages, sections, newPage);
    if (notePass < 4 && (changed || measured.some((size, index) => size > (reserved[index] ?? 0)))) {
      for (const page of pages) page.notes?.remove();
      measured.forEach((size, index) => { reserved[index] = Math.max(size, reserved[index] ?? 0); });
      return this.layoutPages(notePass + 1, reserved);
    }
    const height = pages.at(-1).top + pages.at(-1).height;
    this.column.style.height = `${height}px`;
    this.column.style.overflow = shiftedColumns ? "clip" : "";
    this.sizer.style.width = `${widest * this.zoom}px`;
    this.sizer.style.height = `${height * this.zoom}px`;
    if (sections.some((setup) => setup.ln)) this.numberLines(blocks, pages, sections);
    const columnRect = this.column.getBoundingClientRect();
    for (const node of anchored) {
      const run = this.pageAnchors.get(node);
      const page = pages[run.fixedPage] ?? pages.at(-1);
      if (!node.offsetParent) continue;
      const parent = node.offsetParent.getBoundingClientRect();
      node.style.left = `${(widest - page.width) / 2 + run.fx * PT + (columnRect.left - parent.left) / this.zoom}px`;
      node.style.top = `${page.top + run.fy * PT + (columnRect.top - parent.top) / this.zoom}px`;
    }
    this.drawPages(pages, sections, widest, headings);
    this.pageCount = pages.length;
    this.pageTops = pages.map((page) => page.top);
    this.observer.observe(this.flow, { childList: true, subtree: true, characterData: true });
    this.dispatchEvent(new CustomEvent("pages", { detail: { count: pages.length } }));
  }

  shiftColumnRuns(element, shifts) {
    const range = document.createRange();
    const origin = element.getBoundingClientRect().top;
    const middle = rect => ((rect.top + rect.bottom) / 2 - origin) / this.zoom;
    const pieces = [];
    let index = 0;
    for (const run of element.children) {
      run.normalize();
      const text = run.firstChild;
      if (!text?.length) continue;
      const rects = run.getClientRects();
      if (!rects.length) continue;
      while (index < shifts.length && middle(rects[0]) >= shifts[index].y) index++;
      if (index) pieces.push({ run, offset: 0, ...shifts[index - 1] });
      while (index < shifts.length && middle(rects[rects.length - 1]) >= shifts[index].y) {
        const shift = shifts[index++];
        let low = 0, high = text.length;
        while (low < high) {
          const mid = (low + high) >>> 1;
          range.setStart(text, mid);
          range.setEnd(text, mid + 1);
          if (middle(range.getBoundingClientRect()) < shift.y) low = mid + 1;
          else high = mid;
        }
        if (low < text.length) pieces.push({ run, offset: low, ...shift });
      }
    }
    // Split from the end so offsets remain relative to the original run.
    for (const { run, offset, dx, dy } of pieces.reverse()) {
      const part = offset ? run.cloneNode(false) : run;
      if (offset) {
        part.fragmentOf = run;
        delete part.dataset.m;
        part.append(run.firstChild.splitText(offset));
        run.after(part);
      }
      part.dataset.shifted = "1";
      part.style.position = "relative";
      part.style.left = `${dx}px`;
      part.style.top = `${dy}px`;
    }
  }

  paginateCell(cell, rowY, areaAt) {
    const origin = cell.getBoundingClientRect().top;
    const bottom = parseFloat(getComputedStyle(cell).paddingBottom);
    const blocks = [...cell.children].map(p => {
      const rect = p.getBoundingClientRect();
      return { p, y: rowY + (rect.top - origin) / this.zoom, height: rect.height / this.zoom };
    });
    let shift = 0, index = 0;
    for (const { p, y, height } of blocks) {
      let area = areaAt(index);
      let start = y + shift;
      if (start + height + bottom <= area.bottom + 0.5) continue;
      const layout = p.tagName === "P" ? this.paragraphLines(p) : null;
      if (start > area.top + 0.5 && height <= area.bottom - area.top
        && (p.dataset.kl || !layout?.canStart(area.bottom - start - bottom))) {
        area = areaAt(++index);
        const gap = area.top - start;
        const spacer = document.createElement("div");
        spacer.className = "pages__spacer";
        spacer.contentEditable = "false";
        spacer.setAttribute("aria-hidden", "true");
        spacer.style.height = gap + "px";
        p.before(spacer);
        shift += gap;
        continue;
      }
      if (!layout) continue;
      start += layout.padding;
      const spacers = document.createDocumentFragment();
      for (let from = 0; from < layout.count;) {
        const end = layout.breakAt(from, area.bottom - start - bottom);
        if (end === layout.count) break;
        const boundary = layout.edges[end] - layout.edges[from];
        if (end === from && start <= area.top + layout.padding + 0.5) break;
        area = areaAt(++index);
        spacers.append(this.lineSpacer(area.top - start, boundary ? boundary + 1 : 0));
        shift += area.top - start - boundary;
        start = area.top;
        from = end;
      }
      p.prepend(spacers);
    }
  }

  wrapBands(element, bands, width) {
    // Paired floats let the text run on either side without splitting editable runs.
    const stops = [...new Set([0, ...bands.flatMap(b => [b.start, b.end])])].sort((a, b) => a - b);
    const height = stops.at(-1);
    const extent = side => Math.max(0, ...bands.map(b => b[side] < width ? b[side] : 0));
    const split = Math.floor(Math.max(extent("left"), Math.min(width / 2, width - extent("right"))));
    return ["left", "right"].map(side => {
      const span = side === "left" ? split : width - split;
      const spacer = this.lineSpacer(height, 0);
      const edge = side === "left" ? 0 : span;
      const points = [`${edge}px 0`];
      for (let i = 1; i < stops.length; i++) {
        const from = stops[i - 1], to = stops[i];
        const blocked = Math.max(0, ...bands.filter(b => b.start < to && b.end > from).map(b => b[side]));
        const inset = Math.min(span, blocked);
        const x = side === "left" ? inset : edge - inset;
        points.push(`${x}px ${from}px`, `${x}px ${to}px`);
      }
      points.push(`${edge}px ${height}px`);
      spacer.style.width = side === "left" ? `${split}px` : `calc(100% - ${split}px)`;
      spacer.style.cssFloat = side;
      spacer.style.shapeOutside = `polygon(${points.join(",")})`;
      element.prepend(spacer);
      return spacer;
    });
  }

  lineSpacer(height, inset) {
    const spacer = document.createElement("span");
    spacer.className = "pages__spacer pages__placeholder";
    spacer.contentEditable = "false";
    spacer.setAttribute("aria-hidden", "true");
    spacer.style.cssFloat = "left";
    spacer.style.width = "100%";
    spacer.style.height = height + "px";
    spacer.style.shapeOutside = "inset(" + inset + "px 0 0)";
    return spacer;
  }

  paragraphLines(element) {
    const style = getComputedStyle(element);
    const padding = parseFloat(style.paddingTop) + parseFloat(style.borderTopWidth);
    const origin = element.getBoundingClientRect().top;
    const range = document.createRange();
    range.selectNodeContents(element);
    const lines = [];
    let bottom = -Infinity;
    for (const rect of range.getClientRects()) {
      const middle = (rect.top + rect.bottom) / 2;
      if (!rect.width || !rect.height || middle <= bottom) continue;
      lines.push((middle - origin) / this.zoom - padding);
      bottom = rect.bottom;
    }
    const count = lines.length;
    if (count < 2) return null;
    const edges = [0];
    for (let i = 1; i < count; i++) edges.push((lines[i - 1] + lines[i]) / 2);
    edges.push(2 * lines.at(-1) - edges.at(-1));
    const protect = element.dataset.wc !== "0";
    const breakAt = (from, room) => {
      let end = from;
      while (end < count && edges[end + 1] - edges[from] <= room + 0.5) end++;
      if (protect && end === count - 1 && end - from >= 3) end--;
      return end;
    };
    const canStart = room => {
      const end = breakAt(0, room - padding);
      return end > 0 && end < count && (!protect || (end >= 2 && count - end >= 2));
    };
    return { count, padding, edges, breakAt, canStart };
  }

  numberLines(blocks, pages, sections) {
    const origin = this.column.getBoundingClientRect().top;
    const range = document.createRange();
    let section = 0;
    let previous = -1;
    let next;
    for (const block of blocks) {
      const setup = sections[Math.min(section, sections.length - 1)];
      const lines = setup.ln;
      let index = Number(block.dataset.pageIndex);
      if (!lines) next = undefined;
      else if (next === undefined || (index !== previous && lines.restart === "newPage")) next = lines.start;
      if (lines && block.tagName === "P" && !block.dataset.sln) {
        range.selectNodeContents(block);
        const firstRun = [...block.childNodes].findIndex(child => !child.classList?.contains("pages__spacer"));
        if (firstRun > 0) range.setStart(block, firstRun);
        const rects = [...range.getClientRects()].filter((rect) => rect.height > 0 && rect.width > 0);
        if (!rects.length) rects.push(block.getBoundingClientRect());
        const bottoms = new Map();
        let page = pages[index];
        const left = block.getBoundingClientRect().left;
        const base = parseFloat(block.style.marginLeft) - (this.column.offsetWidth - page.width) / 2;
        for (const rect of rects) {
          const middle = (rect.top + rect.bottom) / 2;
          while (index + 1 < pages.length && (middle - origin) / this.zoom >= pages[index + 1].top) {
            page = pages[++index];
            if (lines.restart === "newPage") next = lines.start;
          }
          const center = base - page.left + ((rect.left + rect.right) / 2 - left) / this.zoom;
          const distance = c => Math.max(c.x * PT - center, center - (c.x + c.w) * PT, 0);
          const column = setup.columns?.reduce((best, c) => !best || distance(c) < distance(best) ? c : best, null);
          if (middle <= (bottoms.get(column) ?? -Infinity)) continue;
          bottoms.set(column, rect.bottom);
          if (next % lines.by === 0) {
            const start = page.left + (column?.x ?? 0) * PT;
            const width = column ? column.w * PT : page.width - page.left - page.right;
            const x = setup.rtl ? start + width + lines.distance * PT : start - lines.distance * PT;
            (page.marks ??= []).push({ number: next, y: (middle - origin) / this.zoom - page.top, x, rtl: setup.rtl });
          }
          next++;
        }
      }
      previous = index;
      if (block.dataset.sb) {
        section++;
        if (sections[section]?.ln?.restart !== "continuous") next = undefined;
      }
    }
  }

  alignMarginTabs(node, style) {
    const tabs = [...node.querySelectorAll(":scope > .pages__tab")];
    if (!tabs.length || tabs.length > style.tabs.length) return;
    const stops = style.tabs.slice(0, tabs.length);
    if (stops.some((stop) => !["center", "right"].includes(stop.a))) return;
    const spans = [document.createElement("span")];
    for (const child of [...node.childNodes]) {
      if (child === tabs[spans.length - 1]) spans.push(document.createElement("span"));
      else spans.at(-1).append(child);
    }
    node.style.display = "grid";
    node.style.alignItems = "baseline";
    node.style.gridTemplateColumns = "100%";
    spans.forEach((span, i) => {
      span.style.gridArea = "1 / 1";
      span.style.justifySelf = "start";
      if (i) {
        const stop = stops[i - 1];
        span.style.position = "relative";
        span.style.left = `${stop.p - (style.il ?? 0)}pt`;
        span.style.transform = stop.a === "right" ? "translateX(-100%)" : "translateX(-50%)";
      }
    });
    node.replaceChildren(...spans);
  }

  drawPages(pages, sections, widest, headings = []) {
    const doc = this.doc;
    // A section that starts its numbers over counts from its start on its first page.
    let counted = 0;
    const numbers = pages.map((page, index) => {
      const starts = index === 0 || pages[index - 1].section !== page.section;
      const start = sections[page.section].ns;
      counted = starts && start !== undefined ? start : counted + 1;
      return counted;
    });
    this.pageNumbers = numbers;
    const titles = new Map();
    const runningTitle = (reference, index) => {
      const key = reference.style.toLowerCase();
      if (!titles.has(key)) {
        const entries = [];
        for (const p of this.flow.querySelectorAll("p[data-st], p[data-h]")) {
          if (p.dataset.st?.toLowerCase() !== key && p.dataset.h !== key) continue;
          entries.push({ page: Number(p.closest("[data-page-index]")?.dataset.pageIndex), value: p.textContent.trim() });
        }
        titles.set(key, entries);
      }
      const entries = titles.get(key);
      const local = entries.filter((entry) => entry.page === index);
      return (local.at(reference.last ? -1 : 0) ?? entries.findLast((entry) => entry.page < index) ?? entries[0])?.value ?? "";
    };
    const counts = new Map();
    for (const page of pages) counts.set(page.section, (counts.get(page.section) ?? 0) + 1);
    const sheets = pages.map((page, index) => {
      const setup = sections[page.section];
      const sheet = document.createElement("div");
      sheet.className = "ds-page pages__sheet";
      sheet.style.top = `${page.top}px`;
      sheet.style.left = `${(widest - page.width) / 2}px`;
      sheet.style.width = `${page.width}px`;
      sheet.style.height = `${page.height}px`;
      for (const { element, rows, top, left } of page.tableHeaders ?? []) {
        const copy = element.cloneNode(false);
        copy.classList.add("pages__table-repeat", "ds-document-content");
        copy.style.margin = "0";
        copy.style.top = top + "px";
        copy.style.left = left + "px";
        copy.removeAttribute("data-id");
        const columns = element.querySelector("colgroup");
        if (columns) copy.append(columns.cloneNode(true));
        const body = copy.createTBody();
        for (const row of rows) {
          const clone = row.cloneNode(true);
          clone.style.transform = "";
          body.append(clone);
        }
        for (const node of copy.querySelectorAll("[data-id]")) node.removeAttribute("data-id");
        sheet.append(copy);
      }
      if (page.notes) {
        if (page.beneath && !setup.va) page.notes.style.top = `${page.textBottom ?? setup.top}px`;
        else page.notes.style.bottom = `${setup.bottom}px`;
        sheet.append(page.notes);
      }
      const firstOfSection = index === 0 || pages[index - 1].section !== page.section;
      const kind = firstOfSection && setup.title ? "first" : doc.evenAndOdd && index % 2 === 1 ? "even" : "default";
      const chapter = setup.nc && headings.findLast((heading) => heading.page <= index && heading.level === setup.nc.l);
      const number = (chapter ? chapter.number + setup.nc.s : "") + formatPageNumber(numbers[index], setup.nf);
      const borders = setup.pb;
      if (borders && (borders.d === "allPages" || (borders.d === "firstPage") === firstOfSection)) {
        const frame = document.createElement("div");
        frame.className = "pages__border";
        const inset = (key) => (borders.s[key] ? borders.s[key].sp + borders.s[key].w / 2 : 0) * PT;
        const edges = { t: ["top", setup.top], l: ["left", page.left], b: ["bottom", setup.bottom], r: ["right", page.right] };
        for (const [key, [side, margin]] of Object.entries(edges)) {
          frame.style[side] = `${borders.fp ? inset(key) : margin - inset(key)}px`;
          const line = borders.s[key];
          if (!line) continue;
          const style = line.st.startsWith("double") ? "double" : line.st.includes("dot") ? "dotted" : line.st.includes("dash") ? "dashed" : "solid";
          const name = side[0].toUpperCase() + side.slice(1);
          frame.style[`border${name}`] = `${Math.max(style === "double" ? 3 : 1, line.w * PT)}px ${style} light-dark(${line.c[0]}, ${line.c[1]})`;
        }
        sheet.append(frame);
      }
      for (const mark of page.marks ?? []) {
        const label = document.createElement("div");
        label.className = "pages__margin-text pages__line-number";
        label.style.top = `${mark.y}px`;
        if (mark.rtl) label.style.left = `${mark.x}px`;
        else label.style.right = `${page.width - mark.x}px`;
        label.textContent = String(mark.number);
        sheet.append(label);
      }
      const mark = setup.head?.[kind]?.watermark ?? setup.foot?.[kind]?.watermark;
      if (mark) {
        const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
        svg.classList.add("pages__watermark");
        const width = (mark.w || 360) * PT;
        const height = (mark.h || 120) * PT;
        svg.setAttribute("width", width);
        svg.setAttribute("height", height);
        svg.style.transform = `translate(-50%, -50%) rotate(${mark.rot}deg)`;
        const label = document.createElementNS(svg.namespaceURI, "text");
        label.setAttribute("y", "80%");
        label.setAttribute("font-size", height * 0.85);
        label.setAttribute("font-family", mark.font || "sans-serif");
        label.setAttribute("textLength", width);
        label.setAttribute("lengthAdjust", "spacingAndGlyphs");
        label.setAttribute("fill", "#" + mark.color);
        label.setAttribute("opacity", mark.opacity);
        label.textContent = mark.text;
        svg.append(label);
        sheet.append(svg);
      }
      for (const [part, isFooter] of [[setup.head, false], [setup.foot, true]]) {
        const text = part?.[kind] ?? (kind !== "default" ? null : part?.default);
        if (!text) continue;
        const element = document.createElement("div");
        element.className = `pages__margin-text ${isFooter ? "pages__footer" : "pages__header"}`;
        element.style.left = `${page.left}px`;
        element.style.right = `${page.right}px`;
        element.style[isFooter ? "bottom" : "top"] = `${(isFooter ? setup.fd : setup.hd) * PT}px`;
        element.style.textAlign = { center: "center", right: "right", both: "justify" }[text.a] ?? "left";
        const resolve = (value) => {
          let margin = value.replaceAll("{PAGE}", () => number).replaceAll("{NUMPAGES}", String(pages.length))
            .replaceAll("{SECTIONPAGES}", String(counts.get(page.section)));
          for (const reference of text.refs ?? []) margin = margin.replaceAll(reference.token, () => runningTitle(reference, index));
          return margin;
        };
        if (text.blocks?.length) {
          for (const block of text.blocks) {
            const node = this.block(block);
            if (block.s?.tabs?.length) this.alignMarginTabs(node, block.s);
            element.append(node);
          }
          const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
          while (walker.nextNode()) walker.currentNode.data = resolve(walker.currentNode.data);
        } else element.textContent = resolve(text.t);
        sheet.append(element);
      }
      return sheet;
    });
    this.sheets.replaceChildren(...sheets);
    this.fitCells(this.sheets);
    this.loadPictures(this.sheets);
    this.drawTextEffects();
  }

  drawTextEffects() {
    this.column.querySelector(".pages__outlines")?.remove();
    const runs = this.column.querySelectorAll("[data-effects]");
    if (!runs.length) return;
    const svg = (name, attributes = {}) => {
      const node = document.createElementNS("http://www.w3.org/2000/svg", name);
      for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
      return node;
    };
    const layer = svg("svg", { class: "pages__outlines", "aria-hidden": "true" });
    const origin = this.column.getBoundingClientRect();
    const paint = grad => {
      const id = "ink-" + crypto.randomUUID();
      const angle = (grad.lin?.[0] ?? 0) * Math.PI / 180;
      const dx = Math.cos(angle) / 2, dy = Math.sin(angle) / 2;
      const [l, t, r, b] = grad.path ?? [];
      const gradient = grad.path
        ? svg("radialGradient", { id, cx: (1 + l - r) / 2, cy: (1 + t - b) / 2 })
        : svg("linearGradient", { id, x1: 0.5 - dx, y1: 0.5 - dy, x2: 0.5 + dx, y2: 0.5 + dy });
      for (const [offset, color, alpha] of grad.stops) {
        gradient.append(svg("stop", { offset, "stop-color": "#" + color, "stop-opacity": alpha }));
      }
      layer.append(gradient);
      return `url(#${id})`;
    };
    const measure = document.createElement("canvas").getContext("2d");
    for (const run of runs) {
      const look = this.doc.runStyles[run.dataset.effects];
      const { stroke, reflection } = look;
      const edge = stroke?.grad ? paint(stroke.grad) : stroke ? "#" + stroke.c : "none";
      const fill = reflection && look.grad ? paint(look.grad) : null;
      const style = getComputedStyle(run);
      const walker = document.createTreeWalker(run, NodeFilter.SHOW_TEXT);
      while (walker.nextNode()) {
        const node = walker.currentNode;
        const range = document.createRange();
        let start = 0;
        while (start < node.length) {
          range.setStart(node, start);
          let end = Math.min(node.length, start + 32);
          range.setEnd(node, end);
          while (end < node.length && range.getClientRects().length <= 1) {
            end = Math.min(node.length, start + (end - start) * 2);
            range.setEnd(node, end);
          }
          if (range.getClientRects().length > 1) {
            let low = start + 1, high = end;
            while (low < high) {
              const mid = Math.ceil((low + high) / 2);
              range.setEnd(node, mid);
              if (range.getClientRects().length > 1) high = mid - 1;
              else low = mid;
            }
            end = low;
            range.setEnd(node, end);
          }
          const rect = range.getBoundingClientRect();
          const text = svg("text", {
            x: (rect.left - origin.left) / this.zoom, y: (rect.top + rect.height / 2 - origin.top) / this.zoom,
            "dominant-baseline": "central", fill: "none", stroke: edge, "stroke-width": (stroke?.w ?? 0) * PT,
            "stroke-linejoin": "round", textLength: rect.width / this.zoom, lengthAdjust: "spacingAndGlyphs",
          });
          for (const key of ["fontFamily", "fontSize", "fontWeight", "fontStyle", "fontFeatureSettings", "letterSpacing", "textTransform"]) {
            text.style[key] = style[key];
          }
          text.textContent = node.data.slice(start, end);
          start = end;
          if (!rect.width || !text.textContent.trim()) continue;
          if (stroke?.grad) layer.append(text);
          if (!reflection) continue;
          const copy = text.cloneNode(true);
          const m = reflection;
          measure.font = `${style.fontStyle} ${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
          measure.textBaseline = "alphabetic";
          const metrics = measure.measureText(text.textContent);
          const baseline = (rect.top + rect.height / 2 - origin.top) / this.zoom
            + (metrics.fontBoundingBoxAscent - metrics.fontBoundingBoxDescent) / 2;
          const top = baseline - metrics.actualBoundingBoxAscent;
          const height = metrics.actualBoundingBoxAscent + metrics.actualBoundingBoxDescent;
          const x = (rect.left - origin.left + rect.width * m.ax) / this.zoom;
          const y = top + height * m.ay;
          const dx = x * (1 - m.sx) - y * m.kx + m.x * PT;
          const dy = y * (1 - m.sy) - x * m.ky + m.y * PT;
          copy.setAttribute("transform", `matrix(${m.sx} ${m.ky} ${m.kx} ${m.sy} ${dx} ${dy})`);
          copy.setAttribute("fill", fill ?? style.color);
          copy.setAttribute("fill-opacity", look.inkAlpha ?? 1);
          copy.setAttribute("stroke-opacity", stroke?.grad ? 1 : stroke?.a ?? 1);
          if (m.blur) copy.style.filter = `blur(${m.blur / 2}pt)`;
          const fade = paint({ lin: [m.angle], stops: [[m.start, "ffffff", m.a], [m.end, "ffffff", m.b]] });
          const id = "fade-" + crypto.randomUUID();
          const mask = svg("mask", { id, maskContentUnits: "objectBoundingBox" });
          mask.append(svg("rect", { width: 1, height: 1, fill: fade }));
          const group = svg("g", { mask: `url(#${id})` });
          group.append(copy);
          layer.append(mask, group);
        }
      }
    }
    this.column.append(layer);
  }

  setZoom(zoom) {
    this.zoom = Math.min(4, Math.max(0.25, zoom));
    this.layoutPages();
    this.dispatchEvent(new CustomEvent("zoom", { detail: this.zoom }));
  }

  /** The page the selection is on, counting from 1. */
  currentPage() {
    const range = document.getSelection()?.rangeCount ? document.getSelection().getRangeAt(0) : null;
    if (!range || !this.flow.contains(range.startContainer) || !this.pageTops) return 1;
    const rect = range.getBoundingClientRect();
    const columnRect = this.column.getBoundingClientRect();
    const y = (rect.top - columnRect.top) / this.zoom;
    let page = 1;
    this.pageTops.forEach((top, index) => {
      if (y >= top) page = index + 1;
    });
    return page;
  }

  // MARK: - Positions

  /** The paragraph element holding a node, or null. */
  paragraphOf(node) {
    if (!node) return null;
    const element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
    const paragraph = element?.closest("p, div:not(.pages__flow):not(.pages__kept)");
    return paragraph && this.flow.contains(paragraph) && !paragraph.closest('[data-k="x"]') ? paragraph : null;
  }

  /** How long a run element is, as the engine counts it. */
  static length(node) {
    if (node.nodeType === Node.TEXT_NODE) return node.data.length;
    if (node.nodeType !== Node.ELEMENT_NODE) return 0;
    if (node.classList.contains("pages__placeholder")) return 0;
    const kind = node.getAttribute(KIND);
    if (kind === "tab" || kind === "page" || kind === "col" || kind === "img" || node.tagName === "BR" || node.tagName === "IMG") return 1;
    if (kind === "tok") return (node.dataset.linear ?? node.textContent).length;
    let total = 0;
    for (const child of node.childNodes) total += PageEditor.length(child);
    return total;
  }

  /** A DOM point as { p: paragraph ID, o: offset }. */
  position(node, offset) {
    let paragraph = this.paragraphOf(node);
    if (!paragraph) {
      // Between blocks: the start of the next paragraph, or the end of the last.
      const child = node === this.flow ? this.flow.children[Math.min(offset, this.flow.children.length - 1)] : null;
      const element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
      if (element?.closest('[data-k="x"]')) return null;
      const selector = 'p:not([data-k="x"] p)';
      paragraph = child?.matches?.("p") ? child : child?.querySelector?.(selector) ?? this.flow.querySelector(selector);
      if (!paragraph) return null;
      return { p: paragraph.dataset.id, o: 0 };
    }
    let total = 0;
    const walk = (current) => {
      if (current === node) {
        if (node.nodeType === Node.TEXT_NODE) {
          total += offset;
        } else {
          for (let index = 0; index < offset && index < node.childNodes.length; index++) total += PageEditor.length(node.childNodes[index]);
        }
        return true;
      }
      if (current.nodeType === Node.ELEMENT_NODE && current !== paragraph && current.getAttribute(KIND)) {
        if (current.contains(node)) {
          // Inside a run that counts as a whole, such as a field: before or after it.
          // Its text may be in parts, each in its own span: at its start only before the first character of the first.
          let atStart = offset === 0;
          for (let inner = node; atStart && inner !== current; inner = inner.parentNode) atStart = inner === inner.parentNode.firstChild;
          if (!atStart) total += PageEditor.length(current);
          return true;
        }
        total += PageEditor.length(current);
        return false;
      }
      if (current.nodeType === Node.TEXT_NODE) {
        total += current.data.length;
        return false;
      }
      for (const child of current.childNodes) if (walk(child)) return true;
      return false;
    };
    walk(paragraph);
    return { p: paragraph.dataset.id, o: total };
  }

  /** The selection as engine positions: { anchor, focus }, or null when it isn't in the pages. */
  selection() {
    const selection = document.getSelection();
    if (!selection?.rangeCount || !this.flow.contains(selection.anchorNode)) return this.lastSelection ?? null;
    const anchor = this.position(selection.anchorNode, selection.anchorOffset);
    const focus = this.position(selection.focusNode, selection.focusOffset);
    if (!anchor || !focus) return null;
    this.lastSelection = { anchor, focus };
    return this.lastSelection;
  }

  editableParagraphs() {
    return [...(this.flow?.querySelectorAll?.('p:not([data-k="x"] p)') ?? [])];
  }

  capturePoint(node, offset) {
    const pos = this.position(node, offset);
    if (!pos) return null;
    const paragraph = this.paragraphOf(node);
    if (!paragraph) return pos;
    const paragraphs = this.editableParagraphs();
    const index = paragraphs.indexOf(paragraph);
    const id = paragraph.dataset?.id;
    const unique = Boolean(id) && paragraphs.filter((candidate) => candidate.dataset?.id === id).length === 1;
    return { p: unique ? id : null, o: pos.o, index };
  }

  captureSelection() {
    const selection = document.getSelection?.();
    if (!selection?.rangeCount || !this.flow?.contains?.(selection.anchorNode)) {
      const fallback = this.selection?.();
      return fallback ? { anchor: { ...fallback.anchor }, focus: { ...fallback.focus } } : null;
    }
    const anchor = this.capturePoint(selection.anchorNode, selection.anchorOffset);
    const focus = this.capturePoint(selection.focusNode, selection.focusOffset);
    if (!anchor || !focus) return null;
    if (anchor.p && focus.p) this.lastSelection = { anchor: { p: anchor.p, o: anchor.o }, focus: { p: focus.p, o: focus.o } };
    return { anchor, focus };
  }

  /** The DOM point for an engine position. */
  point(target) {
    if (!target) return null;
    const { p, o, index } = target;
    let paragraph = p ? this.flow.querySelector(`[data-id="${CSS.escape(p)}"]`) : null;
    if (!paragraph && index != null && index >= 0) {
      const paragraphs = this.editableParagraphs();
      if (paragraphs.length) {
        if (index < paragraphs.length) {
          paragraph = paragraphs[index];
        } else {
          paragraph = paragraphs[paragraphs.length - 1];
          return this.point({ p: paragraph.dataset.id, o: Number.MAX_SAFE_INTEGER });
        }
      }
    }
    if (!paragraph) return null;
    let remaining = o;
    let found = null;
    const walk = (current) => {
      for (const child of current.childNodes) {
        if (found) return;
        if (child.nodeType === Node.TEXT_NODE) {
          if (remaining <= child.data.length) {
            found = { node: child, offset: remaining };
            return;
          }
          remaining -= child.data.length;
        } else if (child.nodeType === Node.ELEMENT_NODE) {
          if (child.classList.contains("pages__placeholder")) continue;
          if (child.getAttribute(KIND) || child.tagName === "BR" || child.tagName === "IMG") {
            const length = PageEditor.length(child);
            if (remaining === 0) {
              found = { node: current, offset: [...current.childNodes].indexOf(child) };
              return;
            }
            if (remaining < length) {
              found = { node: current, offset: [...current.childNodes].indexOf(child) + 1 };
              return;
            }
            remaining -= length;
          } else {
            walk(child);
          }
        }
      }
    };
    walk(paragraph);
    if (found) return found;
    const last = paragraph.lastChild;
    if (last?.nodeType === Node.TEXT_NODE) return { node: last, offset: last.data.length };
    const placeholderIndex = [...paragraph.childNodes].findIndex((child) => child.classList?.contains("pages__placeholder") && !child.classList.contains("pages__spacer") && !child.classList.contains("pages__script-gap"));
    return { node: paragraph, offset: placeholderIndex >= 0 ? placeholderIndex : paragraph.childNodes.length };
  }

  async goToBookmark(name) {
    await this.sync();
    const target = await this.engine.call("bookmarkTarget", { name });
    const point = target.p && this.point(target);
    if (!point) return;
    this.focus();
    this.select(target);
    const element = point.node.nodeType === Node.ELEMENT_NODE ? point.node : point.node.parentElement;
    element?.scrollIntoView({ block: "center" });
  }

  select(anchor, focus = anchor) {
    const start = anchor && this.point(anchor);
    const end = focus && this.point(focus);
    if (!start || !end) return;
    const selection = document.getSelection();
    try {
      selection.setBaseAndExtent(start.node, start.offset, end.node, end.offset);
    } catch {
      // A place that no longer exists: leave the selection be.
    }
  }

  focus() {
    if (!this.flow.contains(document.activeElement)) this.flow.focus({ preventScroll: true });
  }

  // MARK: - Reading edits back

  noteMutations(records) {
    if (!records.length) return;
    for (const record of records) {
      if (record.target === this.flow) {
        this.structureChanged = true;
        for (const node of record.addedNodes) if (node.nodeType === Node.ELEMENT_NODE) {
          delete node.dataset.renderedPage;
          if (node.dataset?.id && this.flow.querySelectorAll(`[data-id="${CSS.escape(node.dataset.id)}"]`).length > 1) {
            delete node.dataset.id;
          }
          this.dirty.add(node);
        }
        continue;
      }
      const top = this.topLevel(record.target);
      if (top) {
        delete top.dataset.renderedPage;
        this.dirty.add(top);
      }
      const p = this.paragraphOf(record.target);
      if (p?.dataset.autospace) p.dataset.respace = "1";
      if (record.type === "childList" && [...record.addedNodes, ...record.removedNodes].some((node) => node.nodeName === "P" || node.nodeName === "DIV")) {
        this.structureChanged = true;
        for (const node of record.addedNodes) {
          if (node.nodeType === Node.ELEMENT_NODE && node.dataset?.id && this.flow.querySelectorAll(`[data-id="${CSS.escape(node.dataset.id)}"]`).length > 1) {
            delete node.dataset.id;
          }
        }
      }
    }
    this.scheduleSync();
    this.paginate();
  }

  topLevel(node) {
    let current = node.nodeType === Node.ELEMENT_NODE ? node : node.parentNode;
    while (current && current.parentNode !== this.flow) current = current.parentNode;
    return current && current.parentNode === this.flow ? current : null;
  }

  async updateFields() {
    return this.enqueueCommand(async () => {
      await this.sync();
      const pages = {};
      for (const paragraph of this.flow.querySelectorAll("p[data-id]")) {
        const index = paragraph.closest("[data-page-index]")?.dataset.pageIndex;
        if (index !== undefined && this.pageNumbers?.[index] !== undefined) pages[paragraph.dataset.id] = this.pageNumbers[index];
      }
      await this.engine.call("updateFields", { pages, count: this.pageCount });
    });
  }

  scheduleSync() {
    clearTimeout(this.syncTimer);
    this.syncTimer = setTimeout(() => this.sync(), SYNC_DELAY);
  }

  /** Sends every queued or unsent edit and finishes any pending redraw. */
  async flush({ allowLocked = true } = {}) {
    while (true) {
      if (this.engine.failure) throw this.engine.failure;
      clearTimeout(this.syncTimer);
      this.syncTimer = null;
      if (!this.composing && this.observer?.takeRecords) this.noteMutations(this.observer.takeRecords());
      if (this.draining) {
        await this.draining;
        continue;
      }
      if ((this.commandDepth ?? 0) > 0) {
        await this.waitForCommands();
        continue;
      }
      if (this.redrawing) {
        await this.redrawing;
        continue;
      }
      if (this.redrawPending && !this.composing && !this.isBusy()) {
        await this.redrawWhenIdle();
        continue;
      }
      if (!this.composing && !this.redrawPending && (this.commandDepth ?? 0) === 0 && this.queuedInputs?.length) {
        if (this.queuedInputs[0].type === "command") {
          await this.drainQueue({ allowLocked });
        } else {
          this.flushQueuedInputs({ allowLocked });
        }
        continue;
      }
      if ((!this.composing && (this.dirty.size || this.structureChanged)) || this.pendingEdits > 0) {
        await this.sync();
        continue;
      }
      await this.syncing;
      if (this.engine.failure) throw this.engine.failure;
      if (this.composing) break;
      if (this.observer?.takeRecords) this.noteMutations(this.observer.takeRecords());
      if (this.draining || (this.commandDepth ?? 0) > 0 || this.redrawing || (this.redrawPending && !this.isBusy()) || this.dirty.size || this.structureChanged || this.pendingEdits > 0) {
        continue;
      }
      if (this.queuedInputs?.length) continue;
      break;
    }
  }

  /** Sends what the browser changed to the engine, if anything. Resolves once the engine has it. */
  sync() {
    clearTimeout(this.syncTimer);
    this.syncTimer = null;
    if (this.composing) return this.syncing;
    if (this.observer?.takeRecords) this.noteMutations(this.observer.takeRecords());
    if (!this.dirty.size && !this.structureChanged) {
      if (this.redrawPending) {
        this.syncing = this.syncing.then(async () => {
          if (this.redrawing) await this.redrawing;
          if (this.redrawPending && !this.composing && !this.isBusy()) await this.redrawWhenIdle();
        }).catch((error) => {
          this.redrawPending = false;
          this.dispatchEvent(new CustomEvent("message", { detail: error.message }));
        });
      }
      return this.syncing;
    }
    if (!this.doc) {
      this.dirty.clear();
      this.structureChanged = false;
      this.newStep = false;
      return this.syncing;
    }
    const ids = new Map();
    for (const element of this.flow.children) {
      const id = element.dataset?.id;
      if (id) ids.set(id, (ids.get(id) ?? 0) + 1);
    }
    const blocks = [];
    let staleIds = false;
    for (const element of this.flow.children) {
      const id = element.dataset?.id;
      if (element.classList?.contains("pages__spacer")) continue;
      if (!id || ids.get(id) > 1) staleIds = true;
      if (id && !this.dirty.has(element) && ids.get(id) === 1) blocks.push({ id });
      else blocks.push(...this.read(element));
    }
    const step = this.newStep || this.structureChanged;
    const drawing = this.doc?.drawing;
    this.dirty.clear();
    this.structureChanged = false;
    this.newStep = false;
    this.pendingEdits += 1;
    this.syncing = this.syncing.then(async () => {
      const trackText = this.engine.info?.trackRevisions === true;
      let result;
      try {
        result = await this.engine.call("edit", { blocks, step, trackText, drawing });
      } finally {
        this.pendingEdits -= 1;
      }
      if (staleIds || this.relabel(result?.labels ?? {}) || trackText || this.redrawPending) await this.redrawWhenIdle();
      this.dispatchEvent(new CustomEvent("edited"));
    }).catch(async (error) => {
      this.dispatchEvent(new CustomEvent("message", { detail: error.message }));
      if (this.engine.info?.protection && !this.engine.failure) await this.redrawWhenIdle().catch(() => {});
    });
    return this.syncing;
  }

  /** Updates list labels that the edit moved on, and says whether new paragraphs still lack the IDs they now have. */
  relabel(labels) {
    for (const [id, label] of Object.entries(labels)) {
      for (const paragraph of this.flow.querySelectorAll(`[data-id="${CSS.escape(id)}"]`)) {
        if (label) paragraph.dataset.l = label;
        else delete paragraph.dataset.l;
      }
    }
    // Paragraphs the browser made, or split off, have no lasting ID until drawn again.
    const seen = new Set();
    let stale = false;
    for (const paragraph of this.flow.querySelectorAll("p")) {
      const id = paragraph.dataset.id;
      if (!id || seen.has(id)) stale = true;
      seen.add(id);
    }
    return stale;
  }

  /** What an element shows, as the engine reads blocks. */
  read(element) {
    if (element.nodeType !== Node.ELEMENT_NODE) {
      const text = element.textContent ?? "";
      return text ? [{ k: "p", r: [{ t: text }] }] : [];
    }
    if (element.getAttribute(KIND) === "x") return [{ k: "x", id: element.dataset.id }];
    if (element.tagName === "TABLE") {
      return [{
        k: "t", id: element.dataset.id,
        rows: [...element.rows].filter((row) => !row.classList.contains("pages__spacer")).map((row) => ({
          id: row.dataset.id,
          c: [...row.cells].map((cell) => ({ id: cell.dataset.id, b: [...cell.children].flatMap(child => child.classList.contains("pages__spacer") ? [] : this.read(child)) })),
        })),
      }];
    }
    // A block the browser nested inside another, such as a <div> in a paragraph: each its own paragraph.
    const nested = [...element.children].filter((child) => ["P", "DIV", "TABLE"].includes(child.tagName) && !child.getAttribute(KIND));
    if (nested.length && element.tagName !== "P") return [...element.childNodes].flatMap((child) => this.read(child));
    return [this.readParagraph(element)];
  }

  readParagraph(paragraph) {
    const runs = [];
    let trailingBreak = null;
    const visit = (node, inherited) => {
      if (node.nodeType === Node.TEXT_NODE) {
        if (node.data) runs.push({ ...inherited, t: node.data });
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE || node.classList.contains("pages__placeholder")) return;
      const run = { ...inherited };
      if (node.dataset.r !== undefined) run.r = Number(node.dataset.r);
      if (node.dataset.m) run.m = node.dataset.m.split(",").map(Number);
      if (node.dataset.p) run.p = JSON.parse(node.dataset.p);
      const kind = node.getAttribute(KIND);
      if (node.tagName === "BR") {
        const entry = { r: run.r, k: "br", ...(run.p ? { p: run.p } : {}) };
        runs.push(entry);
        trailingBreak = entry;
        return;
      }
      if (kind && kind !== "tab" && node.tagName !== "SPAN" && kind !== "img") return;
      if (kind === "tab" || kind === "page" || kind === "col" || kind === "img") {
        runs.push({ r: run.r, k: kind, ...(run.m ? { m: run.m } : {}), ...(run.p ? { p: run.p } : {}) });
        return;
      }
      if (kind === "tok") {
        runs.push({ r: run.r, k: "tok", t: node.dataset.linear ?? node.textContent, ...(run.m ? { m: run.m } : {}) });
        return;
      }
      if (node.tagName === "IMG") return;
      const before = runs.length;
      const { m, ...rest } = run;
      for (const child of node.childNodes) visit(child, rest);
      // Markers ride on the first run they came with.
      if (m && runs.length > before) runs[before].m = m;
      else if (m) runs.push({ ...rest, t: "", m });
    };
    for (const child of paragraph.childNodes) visit(child, {});
    // The browser's own break at the end of a block shows nothing.
    if (trailingBreak && runs.at(-1) === trailingBreak && paragraph.lastChild?.nodeName === "BR") runs.pop();
    const block = { k: "p", r: runs };
    if (paragraph.dataset.id) block.id = paragraph.dataset.id;
    if (paragraph.dataset.m) block.m = paragraph.dataset.m.split(",").map(Number);
    return block;
  }

  // MARK: - Typing

  bindInput() {
    const flow = this.flow;
    flow.addEventListener("compositionstart", () => {
      if (this.observer?.takeRecords) this.noteMutations(this.observer.takeRecords());
      if (this.dirty.size || this.structureChanged) this.sync();
      this.composing = true;
      this.compositionAt = this.captureSelection();
      const paragraph = this.paragraphOf(document.getSelection?.()?.anchorNode)
        ?? (this.compositionAt?.anchor?.p ? this.flow.querySelector(`[data-id="${CSS.escape(this.compositionAt.anchor.p)}"]`) : null);
      this.compositionParagraph = paragraph;
      this.compositionBefore = paragraph ? this.paragraphText(paragraph) : null;
    });
    flow.addEventListener("compositionend", (event) => {
      this.composing = false;
      const style = this.pendingStyle;
      this.pendingStyle = null;
      const at = this.compositionAt;
      const before = this.compositionBefore;
      const paragraph = this.compositionParagraph;
      this.compositionAt = null;
      this.compositionBefore = null;
      this.compositionParagraph = null;
      if (this.redrawPending || (this.commandDepth ?? 0) > 0 || this.draining || this.queuedInputs?.length) {
        const committed = this.committedText(event.data, at, before, paragraph);
        if (this.observer?.takeRecords) this.observer.takeRecords();
        clearTimeout(this.syncTimer);
        this.syncTimer = null;
        this.dirty.clear();
        this.structureChanged = false;
        if (committed) {
          this.queueInput({
            type: "composition",
            data: committed,
            style,
            selection: at,
            inDOM: true,
            paragraph,
          });
        }
        if (this.redrawPending) {
          this.redrawWhenIdle().catch((error) => this.dispatchEvent(new CustomEvent("message", { detail: error.message })));
        } else if ((this.commandDepth ?? 0) === 0 && !this.draining) {
          this.flushQueuedInputs();
        }
        return;
      }
      if (style && event.data) setTimeout(() => this.styleComposed(event.data, style));
      if (flow.querySelector("[data-respace]")) this.paginate();
      if (this.observer?.takeRecords) this.noteMutations(this.observer.takeRecords());
      if (this.dirty.size || this.structureChanged) this.scheduleSync();
    });
    flow.addEventListener("beforeinput", (event) => this.beforeInput(event));
    flow.addEventListener("keydown", (event) => this.keyDown(event));
    flow.addEventListener("paste", (event) => {
      event.preventDefault();
      if (this.isLocked) return;
      const text = event.clipboardData?.getData("text/plain") ?? "";
      if (!text) return;
      if (this.shouldQueueInput()) {
        this.queueInput({ type: "paste", data: text });
        return;
      }
      this.newStep = true;
      this.insertText(text);
    });
    flow.addEventListener("drop", (event) => {
      // Only text moves within the pages; files are opened by the window.
      if ([...(event.dataTransfer?.types ?? [])].includes("Files")) return;
      event.preventDefault();
    });
    flow.addEventListener("mouseup", () => {
      if (this.flow.contains(document.getSelection?.()?.anchorNode ?? null)) {
        this.noteSelectionChange({ force: true });
      }
    });
    flow.addEventListener("click", (event) => {
      const link = event.target.closest?.("[data-href]");
      const mod = /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent) ? event.metaKey : event.ctrlKey;
      if (link && mod) {
        const href = link.dataset.href;
        if (href.startsWith("#")) {
          event.preventDefault();
          this.goToBookmark(href.slice(1)).catch((error) =>
            this.dispatchEvent(new CustomEvent("message", { detail: error.message })));
          return;
        }
        window.open(href, "_blank", "noopener");
      }
    });
    flow.addEventListener("focusout", () => this.sync());
    // Pinching zooms the pages: a trackpad pinch arrives as a wheel with Control held, Safari's as gestures.
    this.host.addEventListener("wheel", (event) => {
      if (!event.ctrlKey) return;
      event.preventDefault();
      this.setZoom(this.zoom * Math.exp(-event.deltaY / 100));
    }, { passive: false });
    let gestureZoom = 1;
    this.host.addEventListener("gesturestart", () => {
      gestureZoom = this.zoom;
    });
    this.host.addEventListener("gesturechange", (event) => this.setZoom(gestureZoom * event.scale));
  }

  beforeInput(event) {
    if (this.isLocked) {
      event.preventDefault();
      return;
    }
    switch (event.inputType) {
      case "historyUndo":
      case "historyRedo":
        event.preventDefault();
        this.dispatchEvent(new CustomEvent("command", { detail: event.inputType === "historyUndo" ? "undo" : "redo" }));
        return;
      case "formatBold":
      case "formatItalic":
      case "formatUnderline":
      case "formatStrikeThrough":
        event.preventDefault();
        this.dispatchEvent(new CustomEvent("command", { detail: { formatBold: "bold", formatItalic: "italic", formatUnderline: "underline", formatStrikeThrough: "strike" }[event.inputType] }));
        return;
      default:
        break;
    }
    if (this.shouldQueueInput() && !event.isComposing && event.inputType !== "insertCompositionText" && event.inputType !== "insertFromComposition") {
      if (event.inputType.startsWith("format")) {
        event.preventDefault();
        return;
      }
      switch (event.inputType) {
        case "insertText":
        case "insertReplacementText":
          event.preventDefault();
          this.queueInput({ type: "insertText", data: event.data ?? "" });
          return;
        case "insertParagraph":
          event.preventDefault();
          this.queueInput({ type: "insertParagraph" });
          return;
        case "insertLineBreak":
          event.preventDefault();
          this.queueInput({ type: "insertLineBreak" });
          return;
        case "deleteContentBackward":
        case "deleteContentForward":
        case "deleteWordBackward":
        case "deleteWordForward":
        case "deleteSoftLineBackward":
        case "deleteSoftLineForward":
        case "deleteByCut":
          event.preventDefault();
          this.queueInput({ type: "delete", inputType: event.inputType });
          return;
        default:
          if (event.cancelable) event.preventDefault();
          return;
      }
    }
    switch (event.inputType) {
      case "insertParagraph":
        this.newStep = true;
        this.pendingStyle = null;
        return;
      case "insertText":
      case "insertReplacementText":
        if (this.pendingStyle && event.data) {
          event.preventDefault();
          this.insertText(event.data, this.pendingStyle);
        } else if (event.cancelable && !event.isComposing && this.replaceStyledText(event.data)) {
          event.preventDefault();
        }
        return;
      default:
        if (event.inputType.startsWith("format")) event.preventDefault();
    }
  }

  paragraphText(paragraph) {
    return this.readParagraph(paragraph).r.map((run) => run.t ?? (run.k === "tab" ? "\t" : "")).join("");
  }

  committedText(data, at, before, paragraph = null) {
    if (data) return data;
    if (before == null) return "";
    const target = paragraph ?? (at?.anchor?.p ? this.flow.querySelector(`[data-id="${CSS.escape(at.anchor.p)}"]`) : null);
    if (!target) return "";
    const after = this.paragraphText(target);
    if (after === before) return "";
    const start = Math.min(at?.anchor?.o ?? 0, at?.focus?.o ?? at?.anchor?.o ?? 0);
    const end = Math.max(at?.anchor?.o ?? 0, at?.focus?.o ?? at?.anchor?.o ?? 0);
    const prefix = before.slice(0, start);
    const suffix = before.slice(end);
    if (after.startsWith(prefix) && after.endsWith(suffix) && after.length >= prefix.length + suffix.length) {
      return after.slice(prefix.length, after.length - suffix.length);
    }
    return "";
  }

  ensureSelectionInFlow() {
    const selection = document.getSelection?.();
    if (this.flow?.querySelector && (!selection?.rangeCount || !this.flow.contains(selection.anchorNode))) {
      const first = this.flow.querySelector("p[data-id]");
      if (first) this.select({ p: first.dataset.id, o: 0 });
    }
  }

  navigationAction(event) {
    const alter = event.shiftKey ? "extend" : "move";
    if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
      const direction = event.key === "ArrowLeft" ? "left" : "right";
      if (isApple) {
        if (event.metaKey && !event.ctrlKey && !event.altKey) return { type: "move", alter, direction, granularity: "lineboundary" };
        if (event.altKey && !event.metaKey && !event.ctrlKey) return { type: "move", alter, direction, granularity: "word" };
      } else if (event.ctrlKey && !event.metaKey && !event.altKey) {
        return { type: "move", alter, direction, granularity: "word" };
      }
      if (!event.metaKey && !event.ctrlKey && !event.altKey) return { type: "move", alter, direction, granularity: "character" };
      return null;
    }
    if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      const direction = event.key === "ArrowUp" ? "backward" : "forward";
      if (isApple) {
        if (event.metaKey && !event.ctrlKey && !event.altKey) return { type: "move", alter, direction, granularity: "documentboundary" };
        if (event.altKey && !event.metaKey && !event.ctrlKey) return { type: "move", alter, direction, granularity: "paragraphboundary" };
      } else if (event.ctrlKey && !event.metaKey && !event.altKey) {
        return { type: "move", alter, direction, granularity: "paragraphboundary" };
      }
      if (!event.metaKey && !event.ctrlKey && !event.altKey) return { type: "move", alter, direction, granularity: "line" };
      return null;
    }
    if (event.key === "Home" || event.key === "End") {
      if (event.metaKey || event.altKey) return null;
      const direction = event.key === "Home" ? "backward" : "forward";
      if (event.ctrlKey) return isApple ? null : { type: "move", alter, direction, granularity: "documentboundary" };
      const inCell = Boolean(this.paragraphOf(document.getSelection?.()?.focusNode)?.closest("td"));
      if (isApple && !event.shiftKey && !inCell) return null;
      const granularity = isApple && event.shiftKey && !inCell ? "documentboundary" : "lineboundary";
      return { type: "move", alter, direction, granularity };
    }
    if (event.key.toLowerCase() === "a" && !event.altKey && !event.shiftKey && (isApple ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey)) {
      return { type: "selectAll" };
    }
    return null;
  }

  replayDelete(inputType) {
    const selection = document.getSelection();
    if (inputType === "deleteContentForward") {
      document.execCommand("forwardDelete");
      return;
    }
    if (selection?.modify && selection.isCollapsed) {
      if (inputType === "deleteWordBackward") selection.modify("extend", "backward", "word");
      else if (inputType === "deleteWordForward") selection.modify("extend", "forward", "word");
      else if (inputType === "deleteSoftLineBackward") selection.modify("extend", "backward", "lineboundary");
      else if (inputType === "deleteSoftLineForward") selection.modify("extend", "forward", "lineboundary");
    }
    document.execCommand("delete");
  }

  flushQueuedInputs({ allowLocked = false } = {}) {
    if ((!allowLocked && this.isLocked) || this.composing || (this.commandDepth ?? 0) > 0 || this.redrawPending || !this.queuedInputs?.length) return;
    if (this.queuedInputs[0].type === "command") {
      if (!this.draining) this.scheduleDrain({ allowLocked });
      return;
    }
    const batch = [];
    while (this.queuedInputs.length && this.queuedInputs[0].type !== "command") {
      batch.push(this.queuedInputs.shift());
    }
    if (!batch.length) return;
    const temporarilyEditable = allowLocked && this.isLocked && this.engine.info?.allowsTyping !== false;
    this.replaying = true;
    try {
      if (temporarilyEditable) this.flow.contentEditable = "true";
      if (this.flow?.isConnected && document.activeElement !== this.flow) this.focus();
      for (const item of batch) {
        if (item.type === "select") {
          if (item.selection) this.select(item.selection.anchor, item.selection.focus);
          this.pendingStyle = null;
          continue;
        }
        if (item.type === "selectAll") {
          document.getSelection?.()?.selectAllChildren(this.flow);
          this.pendingStyle = null;
          continue;
        }
        if (item.type === "move") {
          this.ensureSelectionInFlow();
          document.getSelection?.()?.modify?.(item.alter, item.direction, item.granularity);
          this.pendingStyle = null;
          continue;
        }
        if (item.type === "composition") {
          if (item.inDOM) {
            if (item.style && item.data) this.styleComposed(item.data, item.style);
            const top = item.paragraph && this.flow?.contains?.(item.paragraph) ? this.topLevel(item.paragraph) : null;
            if (top) this.dirty.add(top);
            else this.structureChanged = true;
          } else {
            if (item.selection) this.select(item.selection.anchor, item.selection.focus);
            this.ensureSelectionInFlow();
            this.insertText(item.data, item.style ?? null);
          }
          continue;
        }
        if (item.selection) this.select(item.selection.anchor, item.selection.focus);
        this.ensureSelectionInFlow();
        switch (item.type) {
          case "insertText":
            this.insertText(item.data, item.style ?? this.pendingStyle ?? null);
            break;
          case "paste":
            this.newStep = true;
            this.insertText(item.data);
            break;
          case "insertParagraph":
            this.newStep = true;
            this.pendingStyle = null;
            document.execCommand("insertParagraph");
            break;
          case "insertLineBreak":
            document.execCommand("insertLineBreak");
            break;
          case "tab":
            this.insertElement(() => {
              const tab = document.createElement("span");
              tab.className = "pages__tab";
              tab.setAttribute(KIND, "tab");
              tab.textContent = "\t";
              return tab;
            });
            break;
          case "pageBreak":
            this.insertPageBreak();
            break;
          case "delete":
            this.replayDelete(item.inputType);
            break;
        }
      }
      if (this.observer?.takeRecords) this.noteMutations(this.observer.takeRecords());
      if (this.dirty.size || this.structureChanged) this.scheduleSync();
      const after = this.captureSelection();
      this.lastQueuedSelection = after ? JSON.stringify(after) : null;
    } finally {
      this.replaying = false;
      if (temporarilyEditable) this.applyEditable();
      if (!this.shouldQueueInput()) this.lastQueuedSelection = null;
    }
    if (this.queuedInputs.length && !this.draining) {
      this.scheduleDrain({ allowLocked });
    }
  }

  keyDown(event) {
    if (this.isLocked) {
      if (event.key === "Tab" || (event.key === "Enter" && (event.metaKey || event.ctrlKey))) event.preventDefault();
      return;
    }
    if (event.isComposing || event.keyCode === 229) return;
    if (this.shouldQueueInput()) {
      const move = this.navigationAction(event);
      if (move) {
        event.preventDefault();
        this.queueInput(move);
        return;
      }
    }
    if ((event.key === "Home" || event.key === "End") && !event.metaKey && !event.ctrlKey && !event.altKey) {
      const selection = document.getSelection();
      if (selection?.modify && this.paragraphOf(selection.focusNode)?.closest("td")) {
        event.preventDefault();
        selection.modify(event.shiftKey ? "extend" : "move", event.key === "Home" ? "backward" : "forward", "lineboundary");
        return;
      }
    }
    if (event.key === "Tab" && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      const paragraph = this.paragraphOf(document.getSelection()?.anchorNode);
      if (paragraph?.dataset.l !== undefined) {
        this.dispatchEvent(new CustomEvent("command", { detail: event.shiftKey ? "outdent" : "indent" }));
        return;
      }
      if (event.shiftKey) return;
      if (this.shouldQueueInput()) {
        this.queueInput({ type: "tab" });
        return;
      }
      this.insertElement(() => {
        const tab = document.createElement("span");
        tab.className = "pages__tab";
        tab.setAttribute(KIND, "tab");
        tab.textContent = "\t";
        return tab;
      });
      return;
    }
    if (event.key === "Enter" && (event.metaKey || event.ctrlKey) && !event.altKey) {
      event.preventDefault();
      if (this.shouldQueueInput()) this.queueInput({ type: "pageBreak" });
      else this.insertPageBreak();
    }
  }

  /** The run a new element typed at the caret should take its look from. */
  runAtCaret() {
    const selection = document.getSelection();
    let node = selection?.anchorNode;
    if (node?.nodeType === Node.TEXT_NODE) node = node.parentElement;
    if (node?.dataset?.r !== undefined) return node;
    const paragraph = this.paragraphOf(node);
    if (!paragraph) return null;
    const children = [...paragraph.childNodes];
    const before = children.slice(0, selection.anchorOffset).reverse().find((child) => child.dataset?.r !== undefined);
    return before ?? children.find((child) => child.dataset?.r !== undefined) ?? null;
  }

  /** Puts an element in at the caret, in the look of the run there. */
  insertElement(make) {
    if (this.isLocked && !this.replaying) return;
    const selection = document.getSelection();
    if (!selection?.rangeCount) return;
    const range = selection.getRangeAt(0);
    range.deleteContents();
    const element = make();
    const run = this.runAtCaret();
    if (run) {
      element.dataset.r = run.dataset.r;
      for (const name of run.classList) if (/^r\d+$/.test(name)) element.classList.add(name);
    }
    // Inside a span of text, split it so the element stands between its halves.
    const container = range.startContainer;
    const span = container.nodeType === Node.TEXT_NODE ? container.parentElement : null;
    if (span?.tagName === "SPAN" && span.dataset.r !== undefined && !span.getAttribute(KIND)) {
      const after = span.cloneNode(false);
      after.removeAttribute("data-m");
      const tail = container.splitText(range.startOffset);
      for (let node = tail; node; ) {
        const next = node.nextSibling;
        after.append(node);
        node = next;
      }
      span.after(element);
      if (after.textContent) element.after(after);
    } else {
      range.insertNode(element);
    }
    const caret = document.createRange();
    caret.setStartAfter(element);
    caret.collapse(true);
    selection.removeAllRanges();
    selection.addRange(caret);
  }

  // Replacing an entire run can make the browser discard its formatting spans.
  replaceStyledText(text) {
    const selection = document.getSelection();
    if (!text || /[\r\n]/.test(text) || !selection?.rangeCount || selection.isCollapsed) return false;
    const range = selection.getRangeAt(0);
    const node = range.startContainer;
    if (node !== range.endContainer || node.nodeType !== Node.TEXT_NODE || !this.flow.contains(node) ||
        !node.parentElement.closest("[data-r], .pages__scaled-run") || node.parentElement.closest('[contenteditable="false"]')) return false;
    const start = range.startOffset;
    node.replaceData(start, range.endOffset - start, text);
    selection.collapse(node, start + text.length);
    return true;
  }

  /** Types text at the caret: plain, or in a look turned on with nothing selected. */
  insertText(text, style = null) {
    if (this.isLocked && !this.replaying) return;
    if (this.shouldQueueInput()) {
      this.queueInput({ type: "insertText", data: text, style });
      return;
    }
    const lines = text.replace(/\r\n?/g, "\n").split("\n");
    if (lines.length > 1 && !style) {
      // Pasted lines become paragraphs, as typing them would make them.
      this.newStep = true;
      document.execCommand("insertText", false, lines[0]);
      for (const line of lines.slice(1)) {
        document.execCommand("insertParagraph");
        if (line) document.execCommand("insertText", false, line);
      }
      return;
    }
    if (!style) {
      if (!this.replaceStyledText(text)) document.execCommand("insertText", false, text);
      return;
    }
    let inserted = null;
    this.insertElement(() => {
      const span = document.createElement("span");
      span.dataset.p = JSON.stringify(style);
      span.textContent = text;
      if (style.b) span.style.fontWeight = "700";
      if (style.b === false) span.style.fontWeight = "400";
      if (style.i) span.style.fontStyle = "italic";
      if (style.i === false) span.style.fontStyle = "normal";
      if (style.u) span.style.textDecorationLine = "underline";
      if (style.x) span.style.textDecorationLine = "line-through";
      inserted = span;
      return span;
    });
    // What follows is typed into that run.
    const selection = document.getSelection();
    if (inserted?.firstChild?.nodeType === Node.TEXT_NODE) {
      const caret = document.createRange();
      caret.setStart(inserted.firstChild, inserted.firstChild.data.length);
      caret.collapse(true);
      selection.removeAllRanges();
      selection.addRange(caret);
    }
    this.pendingStyle = null;
  }

  /** Gives text an input method just put before the caret the look turned on for it. */
  styleComposed(text, style) {
    const selection = document.getSelection();
    const { anchorNode: node, anchorOffset: end } = selection;
    if (this.composing || node?.nodeType !== Node.TEXT_NODE || !node.data.slice(0, end).endsWith(text)) return;
    selection.setBaseAndExtent(node, end - text.length, node, end);
    this.insertText(text, style);
  }

  insertPageBreak() {
    if (this.isLocked && !this.replaying) return;
    if (this.shouldQueueInput()) {
      this.queueInput({ type: "pageBreak" });
      return;
    }
    this.newStep = true;
    this.insertElement(() => {
      const element = document.createElement("span");
      element.className = "pages__break";
      element.setAttribute(KIND, "page");
      element.contentEditable = "false";
      return element;
    });
  }

  /** The run formatting of the text at the selection's start, as the engine's run look. */
  lookAtSelection() {
    const selection = document.getSelection();
    if (!this.doc || !selection?.rangeCount || !this.flow.contains(selection.anchorNode)) return null;
    const range = selection.getRangeAt(0);
    let node = range.startContainer;
    if (node.nodeType !== Node.TEXT_NODE) {
      node = node.childNodes[Math.max(0, range.startOffset - (selection.isCollapsed ? 1 : 0))] ?? node;
    }
    const element = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
    const run = element?.closest?.("[class*='r']");
    const index = run ? [...run.classList].find((name) => /^r\d+$/.test(name))?.slice(1) : undefined;
    const look = index !== undefined ? { ...this.doc.runStyles[Number(index)] } : { ...this.doc.runStyles[this.doc.defaults.r] };
    if (this.pendingStyle) Object.assign(look, this.pendingStyle);
    const paragraph = this.paragraphOf(range.startContainer);
    look.paragraphStyle = paragraph?.dataset.st ?? "";
    look.align = paragraph?.style.textAlign || "left";
    look.listed = paragraph?.dataset.l !== undefined;
    look.cell = paragraph?.closest("td")?.dataset.id ?? null;
    look.endCell = this.paragraphOf(range.endContainer)?.closest("td")?.dataset.id;
    return look;
  }

  /** Turns run formatting on or off for what is typed next. */
  setPendingStyle(patch) {
    this.pendingStyle = { ...(this.pendingStyle ?? {}), ...patch };
    this.pendingAt = JSON.stringify(this.selection());
    this.dispatchEvent(new CustomEvent("selection"));
  }

  find(query) {
    const matches = [];
    if (!query) return matches;
    const needle = query.toLocaleLowerCase(this.language);
    for (const paragraph of this.flow.querySelectorAll("p")) {
      const walker = document.createTreeWalker(paragraph, NodeFilter.SHOW_TEXT);
      const nodes = [];
      let text = "";
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (node.parentElement.closest("[contenteditable='false']")) continue;
        nodes.push({ node, start: text.length });
        text += node.data;
      }
      const haystack = text.toLocaleLowerCase(this.language);
      for (let index = haystack.indexOf(needle); index >= 0; index = haystack.indexOf(needle, index + needle.length)) {
        const locate = (offset, atEnd) => {
          const entry = nodes.findLast((candidate) => candidate.start < offset || (!atEnd && candidate.start === offset)) ?? nodes[0];
          return { node: entry.node, offset: offset - entry.start };
        };
        matches.push({ start: locate(index, false), end: locate(index + needle.length, true) });
      }
    }
    return matches;
  }

  /** Selects a match from `find`, scrolling it into view. */
  showMatch(match) {
    const selection = document.getSelection();
    selection.setBaseAndExtent(match.start.node, match.start.offset, match.end.node, match.end.offset);
    const rect = selection.getRangeAt(0).getBoundingClientRect();
    const host = this.host.getBoundingClientRect();
    if (rect.top < host.top + 40 || rect.bottom > host.bottom - 40) {
      this.host.scrollTop += rect.top - host.top - host.height / 3;
    }
  }

  /** The first match at or after the caret, going round to the start. */
  matchAfterCaret(matches) {
    const selection = document.getSelection();
    if (!selection.rangeCount) return 0;
    const caret = selection.getRangeAt(0);
    return Math.max(0, matches.findIndex(({ start }) => caret.comparePoint(start.node, start.offset) >= 0));
  }

  /** Replaces the selected match with text, as typing it would. */
  replaceSelection(text) {
    if (this.isLocked) return;
    this.newStep = true;
    this.focus();
    document.execCommand("insertText", false, text);
  }

  dispose() {
    clearTimeout(this.syncTimer);
    this.syncTimer = null;
    this.dirty.clear();
    this.structureChanged = false;
    this.redrawPending = false;
    this.redrawing = null;
    this.composing = false;
    this.commandDepth = 0;
    this.resolveCommandWaiters();
    for (const item of this.queuedInputs ?? []) {
      if (item.type === "command") item.resolve(undefined);
    }
    this.queuedInputs = [];
    this.draining = null;
    this.replaying = false;
    this.rendering = false;
    this.lastQueuedSelection = null;
    this.compositionAt = null;
    this.compositionBefore = null;
    this.compositionParagraph = null;
    this.doc = null;
    this.renderToken += 1;
    for (const url of this.pictures.values()) URL.revokeObjectURL(url);
    this.pictures.clear();
  }
}

function placeholder() {
  const br = document.createElement("br");
  br.className = "pages__placeholder";
  return br;
}

/** A colour of its own for each reviewer, as Word gives them. */
function reviewerColor(author = "") {
  const palette = ["#da1e28", "#0f62fe", "#24a148", "#8a3ffc", "#ff832b", "#007d79"];
  let hash = 5381;
  for (const char of author) hash = ((hash * 33) + char.codePointAt(0)) | 0;
  return palette[Math.abs(hash) % palette.length];
}

function formatPageNumber(number, format) {
  switch (format) {
    case "lowerRoman": return roman(number).toLowerCase();
    case "upperRoman": return roman(number);
    case "lowerLetter": return letters(number).toLowerCase();
    case "upperLetter": return letters(number);
    default: return String(number);
  }
}

function roman(value) {
  const table = [[1000, "M"], [900, "CM"], [500, "D"], [400, "CD"], [100, "C"], [90, "XC"], [50, "L"], [40, "XL"], [10, "X"], [9, "IX"], [5, "V"], [4, "IV"], [1, "I"]];
  let remaining = value;
  let result = "";
  for (const [amount, numeral] of table) {
    while (remaining >= amount) {
      result += numeral;
      remaining -= amount;
    }
  }
  return result;
}

function letters(value) {
  const letter = String.fromCharCode(65 + ((value - 1) % 26));
  return letter.repeat(Math.floor((value - 1) / 26) + 1);
}
