"""Verify a published Confluence page against the markdown draft it came from.

    python3 -I verify_page.py <saved_page> <draft.md> [--toc 1]
    python3 -I verify_page.py --self-test

<saved_page> is the file getConfluenceContent(detail=full, content_format=html)
was saved to when its result was too large (JSON with data.body.value), or a
plain HTML file. Checks: every code block character for character, h2 titles,
h3/table/row/blockquote/pre/toc counts, and all visible prose word by word
(line breaks ignored, since Confluence wraps table-cell text in <p>).
Prints RESULT: MATCH or MISMATCH; exit code 0 or 1.
"""

from __future__ import annotations

import argparse
import difflib
import html
import json
import re
import sys
import tempfile
from html.parser import HTMLParser
from pathlib import Path
from typing import ClassVar

sys.path.insert(0, str(Path(__file__).resolve().parent))
from md2confluence import FENCE, split_title, to_html  # noqa: E402


class Text(HTMLParser):
    """Visible text; macros (data-type=extension) are skipped."""

    BLOCKS: ClassVar[frozenset[str]] = frozenset(
        {"p", "li", "h1", "h2", "h3", "h4", "pre", "tr", "blockquote"}
    )

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.out: list[str] = []
        self.skip = 0

    def handle_starttag(self, tag, attrs):
        if dict(attrs).get("data-type") == "extension":
            self.skip += 1
        if tag in ("td", "th"):
            self.out.append(" | ")
        if tag in self.BLOCKS:
            self.out.append("\n")

    def handle_endtag(self, tag):
        if tag == "div" and self.skip:
            self.skip -= 1

    def handle_data(self, data):
        if not self.skip:
            self.out.append(data)


def words(fragment: str) -> list[str]:
    fragment = re.sub(r"<pre[^>]*>.*?</pre>", "", fragment, flags=re.DOTALL)
    parser = Text()
    parser.feed(fragment)
    return [w for w in "".join(parser.out).split() if w != "|"]


def code_blocks(fragment: str) -> list[str]:
    return [
        html.unescape(re.sub(r"<[^>]+>", "", c)).rstrip()
        for c in re.findall(r"<pre[^>]*>(.*?)</pre>", fragment, re.DOTALL)
    ]


def h2_titles(fragment: str) -> list[str]:
    return [
        re.sub(r"<[^>]+>", "", h)
        for h in re.findall(r"<h2[^>]*>(.*?)</h2>", fragment, re.DOTALL)
    ]


def counts(fragment: str) -> dict[str, int]:
    return {
        "h3": len(re.findall(r"<h3\b", fragment)),
        "tables": len(re.findall(r"<table\b", fragment)),
        "rows": len(re.findall(r"<tr\b", fragment)),
        "blockquotes": len(re.findall(r"<blockquote\b", fragment)),
        "pre": len(re.findall(r"<pre\b", fragment)),
        "toc": fragment.count('data-extension-key="toc"'),
    }


def load_page(path: Path) -> str:
    raw = path.read_text()
    try:
        return json.loads(raw)["data"]["body"]["value"]
    except (json.JSONDecodeError, KeyError, TypeError):
        return raw


def compare(page: str, md: str, toc: int) -> bool:
    _, body = split_title(md)
    ref = to_html(body, toc=False)
    ok = True

    src = [c.rstrip() for c in FENCE.findall(body)]
    got = code_blocks(page)
    same = sum(a == b for a, b in zip(src, got))
    print(f"code blocks: draft={len(src)} page={len(got)} identical={same}")
    ok &= len(src) == len(got) == same

    h2_ref, h2_pg = h2_titles(ref), h2_titles(page)
    print(f"h2 titles equal: {h2_ref == h2_pg} ({len(h2_pg)})")
    ok &= h2_ref == h2_pg

    c_ref, c_pg = counts(ref), counts(page)
    c_ref["toc"] = toc
    for k, v in c_ref.items():
        print(f"{k}: draft={v} page={c_pg[k]}")
        ok &= v == c_pg[k]

    a, b = words(ref), words(page)
    ops = [
        o
        for o in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
        if o[0] != "equal"
    ]
    print(f"prose words: draft={len(a)} page={len(b)} differing_spans={len(ops)}")
    for tag, i1, i2, j1, j2 in ops[:20]:
        print(f"   {tag}: draft={' '.join(a[i1:i2])!r} page={' '.join(b[j1:j2])!r}")
    ok &= not ops

    print("RESULT:", "MATCH" if ok else "MISMATCH")
    return ok


def self_test() -> None:
    md = (
        "# T\n\nIntro.\n\n## A\n\n| x | y |\n| --- | --- |\n| 1 | 2 |\n\n"
        "```sql\nSELECT a\nFROM t WHERE b < 1\n```\n\n> Note text.\n\n## B\n\nEnd.\n"
    )
    _, body = split_title(md)
    page = to_html(body)  # what md2confluence posts
    # Confluence re-wraps cell text in <p> and adds local ids; prose must still match
    page = re.sub(r"<td>(.*?)</td>", r"<td><p>\1</p></td>", page)
    page = page.replace("<h2>", '<h2 data-local-id="x1">')
    assert compare(page, md, toc=1)
    assert not compare(page.replace("FROM t", "FROM u"), md, toc=1)  # code drift
    assert not compare(page.replace("End.", "Fin."), md, toc=1)  # prose drift
    assert not compare(page, md, toc=0)  # unexpected toc count
    with tempfile.TemporaryDirectory() as d:
        saved = Path(d) / "page.json"
        saved.write_text(json.dumps({"data": {"body": {"value": page}}}))
        assert load_page(saved) == page
    print("self-test ok")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Verify a Confluence page against its draft."
    )
    ap.add_argument("saved_page", nargs="?", type=Path)
    ap.add_argument("draft", nargs="?", type=Path)
    ap.add_argument(
        "--toc", type=int, default=1, help="expected TOC macros (0 if none)"
    )
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        self_test()
        return 0
    if a.saved_page is None or a.draft is None:
        ap.error("saved_page and draft are required")
    return 0 if compare(load_page(a.saved_page), a.draft.read_text(), a.toc) else 1


if __name__ == "__main__":
    sys.exit(main())
