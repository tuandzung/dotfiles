"""Convert a markdown draft into Confluence-ready HTML chunks.

    python3 -I md2confluence.py draft.md out_dir [--no-toc] [--chunk-chars 24000]
    python3 -I md2confluence.py --self-test

Writes out_dir/full.html and out_dir/chunk<N>.html, and prints the page title
(the draft's first "# " line, which is dropped from the body). Chunks split at
<h2> boundaries; post chunk 1 with createConfluenceContent and each later
chunk with an appendNodeToEnd edit. Needs pandoc on PATH.
"""

from __future__ import annotations

import argparse
import html
import re
import subprocess
import sys
import tempfile
from pathlib import Path

TOC = (
    '<div data-type="extension" data-extension-key="toc" '
    'data-extension-type="com.atlassian.confluence.macro.core" '
    'data-parameters=\'{"macroParams":{"minLevel":{"value":"2"},'
    '"maxLevel":{"value":"3"}},"macroMetadata":{"schemaVersion":'
    '{"value":"1"},"title":"Table of Contents"}}\'></div>'
)
FENCE = re.compile(r"^```[\w+-]*[^\n]*\n(.*?)^```", re.DOTALL | re.MULTILINE)
PRE = re.compile(r"<pre[^>]*><code[^>]*>(.*?)</code></pre>", re.DOTALL)


def split_title(md: str) -> tuple[str, str]:
    first, _, rest = md.partition("\n")
    if not first.startswith("# "):
        raise SystemExit("draft must start with '# <page title>'")
    return first[2:].strip(), rest


def to_html(body_md: str, toc: bool = True) -> str:
    h = subprocess.run(
        ["pandoc", "-f", "gfm", "-t", "html", "--wrap=none", "--no-highlight"],
        input=body_md,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    # <pre class="sql"><code> -> <pre><code class="language-sql">
    h = re.sub(r'<pre class="([\w+-]+)"><code>', r'<pre><code class="language-\1">', h)
    h = re.sub(r"<(h[1-6]) id=\"[^\"]*\">", r"<\1>", h)
    h = re.sub(r'<(td|th) style="[^"]*">', r"<\1>", h)
    h = re.sub(r'<ol type="1">', '<ol start="1">', h)
    h = h.replace("&#39;", "'")  # attributes are double-quoted, so this is safe
    # one table row per line: smaller payload, same content
    h = re.sub(
        r"<table>.*?</table>",
        lambda m: re.sub(r">\s*\n\s*<(?!/?(tr|thead|tbody)\b)", "><", m.group(0)),
        h,
        flags=re.DOTALL,
    )
    h = re.sub(r"\n(?=</?(td|th)\b)", "", h)
    if toc:
        i = h.find("</p>")
        i = i + len("</p>") if i >= 0 else 0  # after the intro paragraph
        h = h[:i] + "\n" + TOC + h[i:]
    return h


def chunks(h: str, limit: int) -> list[str]:
    out, cur = [], ""
    for part in re.split(r"(?=<h2>)", h):
        if cur and len(cur) + len(part) > limit:
            out.append(cur)
            cur = ""
        cur += part
    out.append(cur)
    return out


def check(md_body: str, h: str) -> list[str]:
    """Problems that would make the published page differ from the draft."""
    problems = []
    src = [c.rstrip() for c in FENCE.findall(md_body)]
    got = [html.unescape(c).rstrip() for c in PRE.findall(h)]
    if src != got:
        problems.append(
            f"code blocks differ after conversion ({len(src)} vs {len(got)})"
        )
    for bq in re.findall(r"<blockquote>.*?</blockquote>", h, re.DOTALL):
        if "<table" in bq:
            problems.append(
                "table inside a blockquote: Confluence rejects it, move it out"
            )
    return problems


def run(draft: Path, out: Path, toc: bool, limit: int) -> int:
    title, body = split_title(draft.read_text())
    h = to_html(body, toc)
    problems = check(body, h)
    out.mkdir(parents=True, exist_ok=True)
    (out / "full.html").write_text(h)
    parts = chunks(h, limit)
    for n, c in enumerate(parts, 1):
        (out / f"chunk{n}.html").write_text(c)
        heads = [re.sub(r"<[^>]+>", "", x) for x in re.findall(r"<h2>(.*?)</h2>", c)]
        print(f"chunk{n}.html  {len(c):>6} chars  h2: {heads}")
    print(f"title: {title}")
    print(f"total: {len(h)} chars, code blocks: {len(PRE.findall(h))}, toc: {toc}")
    for p in problems:
        print("PROBLEM:", p)
    return 1 if problems else 0


def self_test() -> None:
    md = (
        "# My page\n\nIntro text.\n\n## A\n\n| x | y |\n| --- | --- |\n| 1 | 2 |\n\n"
        "```sql\nSELECT 'a' AS b\nFROM t WHERE c < 1\n```\n\n"
        "> **Note:** quoted\n\n1. one\n2. two\n\n## B\n\nTail.\n"
    )
    title, body = split_title(md)
    assert title == "My page"
    h = to_html(body)
    assert (
        h.index("Intro text.") < h.index('data-extension-key="toc"') < h.index("<h2>A")
    )
    assert '<pre><code class="language-sql">' in h and "&lt; 1" in h
    assert "<tr><td>1</td><td>2</td>" in h and '<ol start="1">' in h
    assert check(body, h) == []
    assert len(chunks(h, 10)) == 3 and "".join(chunks(h, 10)) == h
    bad = "> | a |\n> | --- |\n> | 1 |\n"
    assert check(bad, to_html(bad, toc=False))
    with tempfile.TemporaryDirectory() as d:
        draft = Path(d) / "d.md"
        draft.write_text(md)
        assert run(draft, Path(d) / "out", True, 24000) == 0
    print("self-test ok")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Markdown draft -> Confluence HTML chunks."
    )
    ap.add_argument("draft", nargs="?", type=Path)
    ap.add_argument("out_dir", nargs="?", type=Path)
    ap.add_argument("--no-toc", action="store_true")
    ap.add_argument("--chunk-chars", type=int, default=24000)
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        self_test()
        return 0
    if a.draft is None or a.out_dir is None:
        ap.error("draft and out_dir are required")
    return run(a.draft, a.out_dir, not a.no_toc, a.chunk_chars)


if __name__ == "__main__":
    sys.exit(main())
