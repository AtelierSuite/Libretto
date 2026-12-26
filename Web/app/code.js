// The code editor: plain text and source code in numbered lines, coloured by
// the engine's syntax highlighter (the same one the Apple apps' code editor
// uses), the web's counterpart of their code text view.
//
// The text is typed into a textarea laid exactly over the coloured copy of
// it, so the browser does the typing, the caret and undo, and the colour
// follows a moment behind.

const SYNC_DELAY = 400;

export class CodeEditor extends EventTarget {
  /**
   * @param {HTMLElement} host
   * @param {import("./engine-client.js").EngineClient} engine
   * @param {{ t: (key: string, ...values: any[]) => string }} options
   */
  constructor(host, engine, { t }) {
    super();
    this.host = host;
    this.engine = engine;
    this.t = t;
    this.syncTimer = null;
    this.highlightTimer = null;
    this.syncing = Promise.resolve();
    this.changed = false;
    this.locked = 0;
    this.session = null;
    this.lastText = "";
    this.lastTokens = [];

    host.classList.add("ds-code-editor", "app__code-editor");
    host.innerHTML = `
      <div class="ds-code-editor__gutter app__code-editor-gutter" aria-hidden="true"></div>
      <div class="app__code-editor-stack">
        <div class="ds-code-editor__text app__code-editor-colours" aria-hidden="true"></div>
        <textarea class="ds-code-editor__text app__code-editor-input" spellcheck="false" autocomplete="off" autocapitalize="off" wrap="off"></textarea>
      </div>`;
    this.gutter = host.querySelector(".app__code-editor-gutter");
    this.colours = host.querySelector(".app__code-editor-colours");
    this.input = host.querySelector(".app__code-editor-input");
    this.input.setAttribute("aria-label", t("CodeEditor.TextFile"));
    this.input.setAttribute("aria-autocomplete", "list");

    // Completions for the word being typed, under the caret.
    this.completions = document.createElement("ul");
    this.completions.className = "ds-menu app__code-completions";
    this.completions.id = "app-code-completions";
    this.completions.setAttribute("role", "listbox");
    this.completions.setAttribute("aria-label", t("CodeEditor.Suggestions"));
    this.completions.hidden = true;
    host.querySelector(".app__code-editor-stack").append(this.completions);
    this.completions.addEventListener("pointerdown", (event) => event.preventDefault());
    this.completions.addEventListener("click", (event) => {
      const item = event.target.closest("[data-index]");
      if (item) this.acceptCompletion(Number(item.dataset.index));
    });
    this.offered = [];
    this.highlighted = -1;
    this.suggestTimer = null;

    // On touch screens, the language's symbols and a Tab key, along the bottom.
    this.symbolBar = document.createElement("div");
    this.symbolBar.className = "app__code-symbols";
    this.symbolBar.setAttribute("role", "toolbar");
    this.symbolBar.hidden = true;
    host.append(this.symbolBar);
    this.symbolBar.addEventListener("pointerdown", (event) => {
      if (event.target.closest("button")) event.preventDefault();
    });
    this.symbolBar.addEventListener("click", (event) => {
      const button = event.target.closest("button");
      if (!button) return;
      this.insert(button.dataset.symbol ?? this.indentUnit());
    });
    this.touch = matchMedia("(pointer: coarse)");
    this.touch.addEventListener("change", () => this.showSymbols());

    this.input.addEventListener("input", (event) => {
      if (this.locked > 0) return;
      this.scheduleSuggestions(event);
      this.changed = true;
      this.showText(this.input.value);
      this.scheduleSync();
      clearTimeout(this.highlightTimer);
      this.highlightTimer = setTimeout(() => this.highlight(), 150);
      this.dispatchEvent(new CustomEvent("edited"));
    });
    this.input.addEventListener("keydown", (event) => this.keyDown(event));
    for (const type of ["keyup", "click", "select"]) this.input.addEventListener(type, () => this.dispatchEvent(new CustomEvent("edited")));
    this.input.addEventListener("blur", () => {
      this.hideCompletions();
      this.sync();
    });
    this.input.addEventListener("click", () => this.hideCompletions());
    matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => this.highlight());
  }

  /** Shows the document's text, from the engine. */
  async load() {
    const { text, session } = await this.engine.call("text");
    this.session = session ?? null;
    this.input.value = text;
    this.changed = false;
    this.lastText = text;
    this.lastTokens = [];
    this.showText(text);
    this.input.setSelectionRange(0, 0);
    this.highlight();
    this.hideCompletions();
    await this.loadSymbols();
  }

  /** Fetches the symbols the file's language uses most, for the touch bar. */
  async loadSymbols() {
    try {
      this.symbols = await this.engine.call("symbols");
    } catch {
      this.symbols = [];
    }
    this.showSymbols();
  }

  showSymbols() {
    const symbols = this.symbols ?? [];
    this.symbolBar.hidden = !this.touch.matches || !symbols.length;
    if (this.symbolBar.hidden) return;
    const tab = `<button class="ds-button ds-button--ghost ds-button--xs" type="button" aria-label="${escapeAttribute(this.t("CodeEditor.InsertTab"))}">⇥</button>`;
    this.symbolBar.innerHTML = tab + symbols.map((symbol) =>
      `<button class="ds-button ds-button--ghost ds-button--xs app__code-symbol" type="button" data-symbol="${escapeAttribute(symbol)}">${escapeHTML(symbol)}</button>`).join("");
  }

  // MARK: - Completions

  /** Asks for completions a moment after a letter of a word is typed; anything else puts them away. */
  scheduleSuggestions(event) {
    clearTimeout(this.suggestTimer);
    const typedWord = event.inputType === "insertText" && /^[\p{L}\p{N}_$-]$/u.test(event.data ?? "");
    if (!typedWord && !(event.inputType === "deleteContentBackward" && !this.completions.hidden)) {
      this.hideCompletions();
      return;
    }
    this.suggestTimer = setTimeout(() => this.suggest(), 120);
  }

  async suggest() {
    const { selectionStart: caret, selectionEnd, value: text } = this.input;
    if (caret !== selectionEnd || document.activeElement !== this.input) return this.hideCompletions();
    let offered = [];
    try {
      offered = await this.engine.call("suggest", { text, caret, indent: this.indentUnit() });
    } catch {
      return;
    }
    if (text !== this.input.value || caret !== this.input.selectionStart) return;
    const word = offered[0] ? text.slice(offered[0].start, caret).replace(/^\W+/u, "") : "";
    if (!offered.length || word.length < 2) return this.hideCompletions();
    // A snippet shows the code it puts in, a keyword or word itself, each coloured as the code is.
    const shown = offered.map((item) => (item.kind === "snippet" ? item.preview : item.label).replace(/\n/g, " "));
    let tokens = [];
    try {
      tokens = await this.engine.call("highlight", { text: shown.join("\n"), dark: this.isDark });
    } catch {}
    if (text !== this.input.value || caret !== this.input.selectionStart) return;
    this.offered = offered;
    this.highlighted = 0;
    let lineStart = 0;
    this.completions.innerHTML = offered.map((item, index) => {
      const line = shown[index];
      const html = colouredHTML(line, tokens, lineStart);
      lineStart += line.length + 1;
      return `
      <li class="app__code-completion" role="option" id="app-code-completion-${index}" data-index="${index}" aria-label="${escapeAttribute(line)}">
        <span class="app__code-completion-kind" aria-hidden="true">${item.kind === "snippet" ? "{}" : ""}</span><span class="app__code-completion-code">${html}</span>
      </li>`;
    }).join("");
    this.completions.hidden = false;
    this.placeCompletions(offered[0].start);
    this.input.setAttribute("aria-controls", this.completions.id);
    this.input.setAttribute("aria-expanded", "true");
    this.highlightCompletion(0);
  }

  /** Puts the list just under the word, its code lined up with the word's, in the text's own coordinates. */
  placeCompletions(caret) {
    const text = this.input.value;
    const lineStart = text.lastIndexOf("\n", caret - 1) + 1;
    const line = text.slice(0, lineStart).split("\n").length - 1;
    let column = 0;
    for (const character of text.slice(lineStart, caret)) column = character === "\t" ? (Math.floor(column / 4) + 1) * 4 : column + 1;
    const style = getComputedStyle(this.input);
    const lineHeight = parseFloat(style.lineHeight) || 20;
    if (!this.characterWidth) {
      const canvas = document.createElement("canvas").getContext("2d");
      canvas.font = `${style.fontSize} ${style.fontFamily}`;
      this.characterWidth = canvas.measureText("0000000000").width / 10 || 8;
    }
    const code = this.completions.querySelector(".app__code-completion-code");
    const inset = code ? code.offsetLeft + this.completions.clientLeft : 0;
    this.completions.style.left = `${Math.max(0, parseFloat(style.paddingLeft) + column * this.characterWidth - inset)}px`;
    this.completions.style.top = `${parseFloat(style.paddingTop) + (line + 1) * lineHeight + 2}px`;
  }

  highlightCompletion(index) {
    this.highlighted = index;
    for (const item of this.completions.children) {
      const on = Number(item.dataset.index) === index;
      item.toggleAttribute("data-highlighted", on);
      item.setAttribute("aria-selected", String(on));
      if (on) item.scrollIntoView({ block: "nearest" });
    }
    this.input.setAttribute("aria-activedescendant", `app-code-completion-${index}`);
  }

  hideCompletions() {
    clearTimeout(this.suggestTimer);
    if (this.completions.hidden) return;
    this.completions.hidden = true;
    this.offered = [];
    this.input.setAttribute("aria-expanded", "false");
    this.input.removeAttribute("aria-activedescendant");
  }

  acceptCompletion(index) {
    const item = this.offered[index];
    this.hideCompletions();
    if (!item) return;
    this.input.focus();
    this.input.setSelectionRange(item.start, item.end);
    this.insert(item.text);
    this.input.setSelectionRange(item.caret, item.caret);
    this.dispatchEvent(new CustomEvent("edited"));
  }

  /** Lays the text out, keeping existing token colours shifted around the edit until fresh tokens arrive. */
  showText(text) {
    const lines = text.split("\n").length;
    if (lines !== this.lineTotal) {
      this.lineTotal = lines;
      this.gutter.textContent = Array.from({ length: lines }, (_, index) => index + 1).join("\n");
    }
    if (this.lastTokens.length && text !== this.lastText) {
      this.lastTokens = shiftTokens(this.lastTokens, this.lastText, text);
    }
    this.lastText = text;
    if (this.lastTokens.length) {
      this.renderColours(text, this.lastTokens);
    } else if (this.colours.textContent !== text + "\n") {
      this.colours.textContent = text + "\n";
    }
  }

  get isDark() {
    const theme = document.documentElement.dataset.theme;
    return theme ? theme === "dark" : matchMedia("(prefers-color-scheme: dark)").matches;
  }

  /** Colours the text by its syntax, as the engine reads it. */
  async highlight() {
    const text = this.input.value;
    if (!text) {
      this.lastText = "";
      this.lastTokens = [];
      return;
    }
    let tokens = [];
    try {
      tokens = await this.engine.call("highlight", { text, dark: this.isDark });
    } catch {
      return;
    }
    if (text !== this.input.value) return;
    this.lastText = text;
    this.lastTokens = tokens;
    this.renderColours(text, tokens);
  }

  renderColours(text, tokens) {
    const fragment = document.createDocumentFragment();
    let location = 0;
    for (const [start, length, colour] of tokens) {
      if (start < location || start + length > text.length) continue;
      if (start > location) fragment.append(text.slice(location, start));
      const span = document.createElement("span");
      span.style.color = colour;
      span.textContent = text.slice(start, start + length);
      fragment.append(span);
      location = start + length;
    }
    fragment.append(text.slice(location) + "\n");
    this.colours.replaceChildren(fragment);
  }

  scheduleSync() {
    clearTimeout(this.syncTimer);
    this.syncTimer = setTimeout(() => this.sync(), SYNC_DELAY);
  }

  lock() {
    this.locked = (this.locked ?? 0) + 1;
    this.input.readOnly = true;
    this.hideCompletions();
  }

  unlock() {
    this.locked = Math.max(0, (this.locked ?? 0) - 1);
    this.input.readOnly = this.locked > 0;
  }

  dispose() {
    clearTimeout(this.syncTimer);
    this.syncTimer = null;
    clearTimeout(this.highlightTimer);
    this.highlightTimer = null;
    this.changed = false;
    this.session = null;
    this.hideCompletions();
  }

  /** Gives the engine the text as typed. Resolves once it has it. */
  sync() {
    clearTimeout(this.syncTimer);
    this.syncTimer = null;
    if (!this.changed) return this.syncing;
    this.changed = false;
    const text = this.input.value;
    const session = this.session;
    this.syncing = this.syncing.then(() => this.engine.call("setText", session ? { text, session } : { text }))
      .catch((error) => this.dispatchEvent(new CustomEvent("message", { detail: error.message })));
    return this.syncing;
  }

  keyDown(event) {
    if (this.locked > 0) {
      event.preventDefault();
      return;
    }
    if (event.isComposing || event.keyCode === 229) return;
    if (!this.completions.hidden && !event.metaKey && !event.ctrlKey && !event.altKey) {
      const count = this.offered.length;
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        this.highlightCompletion((this.highlighted + (event.key === "ArrowDown" ? 1 : count - 1)) % count);
        return;
      }
      if ((event.key === "Tab" && !event.shiftKey) || event.key === "Enter") {
        event.preventDefault();
        this.acceptCompletion(this.highlighted);
        return;
      }
      if (event.key === "Escape") {
        event.preventDefault();
        this.hideCompletions();
        return;
      }
      if (event.key.startsWith("Arrow") || event.key === "Home" || event.key === "End") this.hideCompletions();
    }
    if (event.key === "Tab" && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      const { selectionStart: start, selectionEnd: end, value } = this.input;
      const unit = this.indentUnit();
      if (start === end && !event.shiftKey) {
        this.insert(unit);
        return;
      }
      // Indent or outdent every selected line.
      const lineStart = value.lastIndexOf("\n", start - 1) + 1;
      const block = value.slice(lineStart, end);
      const lines = block.split("\n");
      const changed = lines.map((line) => {
        if (!event.shiftKey) return line.length ? unit + line : line;
        if (line.startsWith("\t")) return line.slice(1);
        return line.replace(new RegExp(`^ {1,${unit === "\t" ? 4 : unit.length}}`), "");
      }).join("\n");
      this.input.setSelectionRange(lineStart, end);
      document.execCommand("insertText", false, changed);
      this.input.setSelectionRange(lineStart, lineStart + changed.length);
      return;
    }
    if (event.key === "Enter" && !event.metaKey && !event.ctrlKey) {
      // A new line starts as indented as the one it follows.
      event.preventDefault();
      const { selectionStart: start, value } = this.input;
      const lineStart = value.lastIndexOf("\n", start - 1) + 1;
      const indent = /^[ \t]*/.exec(value.slice(lineStart, start))[0];
      this.insert(`\n${indent}`);
    }
  }

  /** What one level of indentation is in this file: a tab, or as many spaces as its lines are indented by. */
  indentUnit() {
    const lines = this.input.value.split("\n").slice(0, 400);
    let tabs = 0;
    const widths = new Map();
    for (const line of lines) {
      if (line.startsWith("\t")) tabs++;
      const spaces = /^ +(?=\S)/.exec(line)?.[0].length;
      if (spaces) widths.set(spaces, (widths.get(spaces) ?? 0) + 1);
    }
    const spaced = [...widths.values()].reduce((sum, count) => sum + count, 0);
    if (tabs >= spaced) return tabs ? "\t" : "    ";
    const smallest = Math.min(...widths.keys());
    return " ".repeat(smallest === 2 ? 2 : 4);
  }

  /** Types text at the caret, as if typed, so the browser can undo it. */
  insert(text) {
    if (this.locked > 0) return;
    this.input.focus();
    if (!document.execCommand("insertText", false, text)) {
      const { selectionStart: start, selectionEnd: end } = this.input;
      this.input.setRangeText(text, start, end, "end");
      this.input.dispatchEvent(new Event("input"));
    }
  }

  focus() {
    this.input.focus({ preventScroll: true });
  }

  selectAll() {
    this.input.focus();
    this.input.select();
  }

  selectedText() {
    return this.input.value.slice(this.input.selectionStart, this.input.selectionEnd);
  }

  lineCount() {
    return this.input.value.split("\n").length;
  }

  /** Where the caret is, counting lines and columns from 1. */
  caret() {
    const before = this.input.value.slice(0, this.input.selectionStart);
    const line = before.split("\n").length;
    return { line, column: before.length - before.lastIndexOf("\n") };
  }

  goToLine(number) {
    const lines = this.input.value.split("\n");
    const start = lines.slice(0, number - 1).reduce((sum, line) => sum + line.length + 1, 0);
    this.input.focus();
    this.input.setSelectionRange(start, start + (lines[number - 1]?.length ?? 0));
    this.reveal(start);
  }

  /** Scrolls a place in the text into view. */
  reveal(index) {
    const line = this.input.value.slice(0, index).split("\n").length - 1;
    const lineHeight = parseFloat(getComputedStyle(this.input).lineHeight) || 20;
    const top = line * lineHeight;
    if (top < this.host.scrollTop || top > this.host.scrollTop + this.host.clientHeight - lineHeight * 2) {
      this.host.scrollTop = Math.max(0, top - this.host.clientHeight / 3);
    }
  }

  find(query) {
    if (!query) return [];
    const haystack = this.input.value.toLocaleLowerCase();
    const needle = query.toLocaleLowerCase();
    const matches = [];
    for (let index = haystack.indexOf(needle); index >= 0; index = haystack.indexOf(needle, index + needle.length)) {
      matches.push({ start: index, end: index + needle.length });
    }
    return matches;
  }

  showMatch(match) {
    this.input.focus();
    this.input.setSelectionRange(match.start, match.end);
    this.reveal(match.start);
  }

  /** The first match at or after the caret, going round to the start. */
  matchAfterCaret(matches) {
    return Math.max(0, matches.findIndex((match) => match.start >= this.input.selectionEnd));
  }

  replaceSelection(text) {
    this.insert(text);
  }

  replaceAll(query, replacement) {
    const matches = this.find(query);
    for (const match of matches.reverse()) {
      this.input.setSelectionRange(match.start, match.end);
      this.insert(replacement);
    }
  }
}

/** Shifts existing syntax tokens around a single text edit so untouched text keeps its colour while typing. */
function shiftTokens(tokens, oldText, newText) {
  let prefix = 0;
  const minLen = Math.min(oldText.length, newText.length);
  while (prefix < minLen && oldText.charCodeAt(prefix) === newText.charCodeAt(prefix)) prefix++;
  let oldEnd = oldText.length;
  let newEnd = newText.length;
  while (oldEnd > prefix && newEnd > prefix && oldText.charCodeAt(oldEnd - 1) === newText.charCodeAt(newEnd - 1)) {
    oldEnd--;
    newEnd--;
  }
  const delta = newEnd - oldEnd;
  const shifted = [];
  for (const [start, length, colour] of tokens) {
    const end = start + length;
    if (end <= prefix) {
      shifted.push([start, length, colour]);
    } else if (start >= oldEnd) {
      shifted.push([start + delta, length, colour]);
    } else if (start < prefix && end > oldEnd && length + delta > 0) {
      // Edit stayed strictly inside a token (e.g. typing inside a string or comment): grow/shrink it in place.
      shifted.push([start, length + delta, colour]);
    }
  }
  return shifted;
}

/** `line`, which starts at `offset` in the text `tokens` colour, as HTML coloured by them. */
function colouredHTML(line, tokens, offset) {
  let html = "";
  let location = 0;
  for (const [start, length, colour] of tokens) {
    const from = start - offset;
    if (from < location || from + length > line.length) continue;
    if (from > location) html += escapeHTML(line.slice(location, from));
    html += `<span style="color:${escapeAttribute(colour)}">${escapeHTML(line.slice(from, from + length))}</span>`;
    location = from + length;
  }
  return html + escapeHTML(line.slice(location));
}

function escapeHTML(text) {
  return String(text).replace(/[&<>"']/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[character]);
}

const escapeAttribute = escapeHTML;
