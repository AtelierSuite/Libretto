---
name: document-tasks
description: Use when the person asks, in any language, to find, read, summarise, answer a question about, add to, correct or share a document in Libretto, such as a Word document, Pages document, Markdown note or text file, for example "summarise this document", "what does my lease say about pets?", "add the decision to the meeting notes", "change Tuesday to Wednesday in the itinerary", 「この書類を要約して」, 「契約書の解約条件は？」 or 「議事録に決定事項を追加して」. Covers choosing the document, reading long documents a section at a time, and changing them safely.
---

# Working with documents in Libretto

Libretto opens Word documents (.docx, .docm), Pages documents, Markdown, plain text and source code. Formatted documents are read and written as Markdown: `#` headings, `-` and `1.` lists, `**bold**`, `*italic*` and `|` tables. Markdown and text files are read and written as their own lines.

## Choosing the document

- "This document", "here" or no name: leave Document empty. Libretto uses the document on screen.
- A name or a subject ("my lease", "the trip itinerary"): pass the matching Document. Documents can be found by name, heading or what they say, so "the pets clause" can find a lease whose file is called "Flat 2026".
- If several documents match and the request doesn't settle it, ask which one. Don't guess.
- Only documents that have been opened in Libretto can be found. If none matches, say so and suggest opening the document in Libretto once.

## Reading, summarising and answering questions

1. For a short document, or a summary of the whole, use Get Document Text and work from what it returns.
2. For a long document, first use Get Document Outline. Then read only the sections that matter with Get Document Text and a Section, passing the heading's words without the `#` marks.
3. To answer a question about a detail, such as a date, a name or a clause, use Find in Document with a few distinctive words first, then read that section if the matches aren't enough.
4. Answer from the document's own words. Quote short passages when exactness matters, say which section they are from, and say plainly when the document doesn't cover the question.
5. If the text ends with a note that the document is longer, read the remaining sections before summarising the whole.

## Changing a document

Changes are saved to the file straight away, so do only what was asked.

- To add something, use Add to Document. Pass a Section to put it at the end of that heading's section, for example the decision under "Decisions"; otherwise it goes at the end. Write it as Markdown that matches the document: a list item if the section is a list, a `##` heading for a new part.
- To correct a word, name or figure everywhere, use Replace Text in Document with the exact text as it appears, including capitals. Find it first if unsure. Libretto asks the person to confirm before replacing.
- To rewrite a passage ("make the introduction friendlier", "shorten the summary"), read that section, write the new version, then use Rewrite Document with that Section. Keep the person's facts, names and figures. Leave Section empty only when the person asked for the whole document to be replaced. Libretto asks the person to confirm before rewriting.
- Pages documents can take only some changes; if Libretto says a change can't be saved there, pass that on. Documents Libretto only reads can't be changed.

## Sharing

- To send or attach a document, use Export Document. PDF is best for reading or printing; choose Word Document, Markdown or Plain Text when the person asks for an editable file.
- To show the document to the person, use Open Document.
