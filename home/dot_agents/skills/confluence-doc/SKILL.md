---
name: confluence-doc
description: Confluence page from a reviewed markdown draft, proven to match after publishing - lint code blocks, normalise numbers/dates, convert to HTML with a table of contents, post in chunks, verify with Python. Use when the user asks to create or update a Confluence doc, page or subpage ("tạo doc confluence", "cập nhật trang confluence").
---

# Confluence doc

Done means: the owner approved the draft, every code block lints clean and
every result on the page comes from a run you observed, and `verify_page.py`
prints `RESULT: MATCH` for the published page. A page that only looks posted
is not done.

Scripts live in `scripts/` next to this file; call them by absolute path. The
`.py` ones run with `python3 -I`; `lint_code_blocks.sh` is Bash on dybatpho
(found through `DYBATPHO_INIT`, default
`~/Dotfiles/scripts/lib/dybatpho/init.sh`) and takes options before the
draft. Each script has `--self-test` for when one misbehaves.

## House style

The owner's standing preferences for every page:

- **Language**: Vietnamese, clear, concise, natural voice. Identifiers, code
  and table/column names stay as written.
- **Numbers** en-US (`1,060,318`, `2.96%`); **dates** `dd-MM-YYYY` as plain
  text. Confluence `<time>` nodes re-render dates in another format, so keep
  dates as text.
- **Links**: every Confluence page ID in prose is a link
  (`[21209526](https://<site>/wiki/spaces/<KEY>/pages/21209526)`).
- **Pushback**: where the source asks for something the data contradicts (a
  threshold that fails daily, an impossible 100%), state it on the page with
  the numbers in a `> **Phản biện:**` note. The owner wants counter-arguments,
  not agreement.
- **Evidence appendix**: when a note rests on data ("72% of NULLs come from
  box X"), add an appendix with the exact query and its result table, and link
  the note to it, so a reader can re-run it.
- **Table of contents** (h2–h3) at the top; `md2confluence.py` adds it.

## Workflow

### 1. Gather

Read the source/parent pages with the Atlassian MCP (`getConfluenceContent`;
`searchConfluence` with `ancestor = <id>` for children). Note `cloudId`,
`spaceId` and the parent page ID. Put real decisions (scope, placement,
thresholds) to the owner before drafting.

### 2. Draft

One markdown file per page in the scratchpad, line 1 `# <page title>` (it
becomes the title and leaves the body). Keep tables outside blockquotes:
Confluence rejects a table nested in a quote. Run any code whose results the
page reports, and write the observed results.

Done when every section is written and every reported number has a run behind
it.

### 3. Lint every code block

```bash
scripts/lint_code_blocks.sh [--sql-dialect <dialect>] <draft.md>
```

Python goes through ruff with `scripts/ruff.toml`, SQL through sqlfluff with
`scripts/sqlfluff.cfg` (dialect `trino` unless `--sql-dialect` says
otherwise), shell through `shellcheck`, JSON through a parse. Both configs
follow the team's Airflow repos, so a snippet lints as it would there; ruff's
is trimmed for snippets (no docstring or required-import rules). Configs in
the working directory are ignored. Fix each failure in the draft.
Auto-fixers can change meaning (`sqlfluff fix` once turned `AS j ON` into
`AS jON`, invisible to a whitespace-only diff), so after any fix re-lint and
re-run the code behind the page's numbers.

Done when the script prints `failed=0`.

### 4. Normalise numbers and dates

```bash
python3 -I scripts/relocale.py <draft.md> --year <YYYY>
```

It rewrites prose only and lists leftovers. A `d/m` leftover is a short date
(rewrite it as `dd-MM-YYYY`) or a fraction such as "1/5 ngày" (keep it).

Done when `relocale.py <draft.md> --check` lists only fractions.

### 5. Owner review

Give the draft's absolute path and a short summary: what each section covers,
which checks fail on day one, any decision you took. Post only after the owner
approves.

### 6. Publish

1. Once per task, read the format guide:
   `executeRead(name="getContentFormatGuide", inputs={"toolName": "createConfluencePage"})`
   and the `page-html/v1/embeddings` reference it names. Skip Remix visuals
   on code- or table-heavy docs unless asked.
2. `python3 -I scripts/md2confluence.py <draft.md> <out_dir>` prints the title
   and `chunk<N>.html` files (split at `<h2>`, about 24,000 chars each). Fix
   any `PROBLEM:` line in the draft and re-run.
3. Read `chunk1.html`; send it byte for byte as the body of
   `createConfluenceContent(contentType="page", parent={"spaceId", "parentContentId"}, body={"format": "html", "value": ...})`.
4. For each later chunk, read it and send
   `updateConfluenceContent(edits=[{"name": "appendNodeToEnd", "value": <chunk>}], snapshotToken=<previous response's token>)`.

Done when every chunk is on the page.

### 7. Verify

Fetch `getConfluenceContent(content_id=<id>, detail="full", content_format="html")`.
A large page overflows the tool result; the error names the file it was saved
to. Then:

```bash
python3 -I scripts/verify_page.py <saved_file> <draft.md> [--toc 0]
```

It compares every code block character for character, h2 titles, structure
counts, and all prose word by word. On `MISMATCH`, read the listed spans and
fix the page through step 8.

Done when it prints `RESULT: MATCH`.

### 8. Edit a published page

The draft stays the source of truth: change it first, re-lint, re-run affected
code, then patch only the changed nodes.

1. Fetch the page HTML (saved file as in step 7) and its `snapshotToken`.
2. For each changed block, take the `data-local-id` of its **outer** element
   (table, p, pre, blockquote, ul). An id near a blockquote can belong to its
   inner `<p>`; confirm which tag owns it.
3. Re-run `md2confluence.py` and take the matching blocks from `full.html`.
4. Send all changes in one call:
   `edits=[{"name": "replaceNode", "localId": ..., "value": ...}, ...]` with a
   short `versionMessage`. A small addition, such as a TOC on an older page,
   fits `insertNodeAfter` on the intro paragraph's id.
5. Verify again (step 7).

### 9. Report

Give the page link(s), the version, and a small table of what the verifier
compared (code blocks, structure, prose words) with the result. Name anything
left unverified and why.

## Gotchas

- An oversized tool result is saved to a file: parse it with Python rather
  than reading it into context.
- The shell hook blocks redirects to computed paths (`> "$VAR/x"`) and
  `rm -rf`: write files with Python or the Write tool to literal scratchpad
  paths.
- Percentages from code: check small values against raw counts. Integer or
  fixed-scale decimal division can print `0.0000%` for a non-zero count and
  turn a real failure into a pass.
- A linter on PATH can be a broken shim; `lint_code_blocks.sh` falls back to
  `uvx ruff` / `uvx sqlfluff` on its own.
