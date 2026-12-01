"""Normalise numbers and dates in a markdown draft's prose.

    python3 -I relocale.py draft.md [--year 2026]     # rewrite in place
    python3 -I relocale.py draft.md --check           # report leftovers only
    python3 -I relocale.py --self-test

Numbers -> en-US (1,060,318 and 2.96%); vi-VN input (1.060.318, 2,96%) is
converted. Dates -> dd-MM-YYYY: ISO dates (2026-11-29) and range tails
("2026-11-07 đến 11-15") are converted. Short day/month like "29/11" is only
reported, never converted, because "1/5 ngày" (a fraction) looks the same.
Fenced code blocks and `inline code` are never touched.
"""

from __future__ import annotations

import argparse
import datetime as dt
import re
import sys
from pathlib import Path

CODE = re.compile(r"(```.*?```|`[^`\n]*`)", re.DOTALL)
LEFTOVERS = {
    "vi thousands (1.234.567)": r"\b\d{1,3}(?:\.\d{3}){2,}\b",
    "decimal comma (2,96)": r"(?<![\d,])\d+,\d{1,2}(?![\d,])",
    "ISO date": r"\b\d{4}-\d{2}-\d{2}\b",
    "short date or fraction (d/m)": r"\b\d{1,2}/\d{1,2}\b",
}


def convert(prose: str, year: int) -> str:
    # decimal comma -> placeholder, vi thousands dot -> comma, placeholder -> dot
    prose = re.sub(r"(?<=\d),(?=\d{1,2}(?!\d))", "\x00", prose)
    prose = re.sub(
        r"\b\d{1,3}(?:\.\d{3})+\b", lambda m: m.group(0).replace(".", ","), prose
    )
    prose = prose.replace("\x00", ".")
    prose = re.sub(r"\b(\d{4})-(\d{2})-(\d{2})\b", r"\3-\2-\1", prose)
    # "dd-MM-YYYY đến MM-DD" range tail (written after the ISO conversion above)
    return re.sub(r"(đến |to )(\d{2})-(\d{2})\b(?!-)", rf"\1\3-\2-{year}", prose)


def split(md: str) -> list[str]:
    """Even items are prose, odd items are code (fenced or inline)."""
    return CODE.split(md)


def leftovers(md: str) -> dict[str, list[str]]:
    prose = "".join(p for i, p in enumerate(split(md)) if i % 2 == 0)
    found = {k: sorted(set(re.findall(rx, prose))) for k, rx in LEFTOVERS.items()}
    return {k: v for k, v in found.items() if v}


def self_test() -> None:
    y = 2026
    assert convert("1.060.318 và 2,96%", y) == "1,060,318 và 2.96%"
    assert convert("0,97–1,42, check 1.2, 1.3", y) == "0.97–1.42, check 1.2, 1.3"
    assert convert("ngày 2026-11-29", y) == "ngày 29-11-2026"
    assert convert("2026-11-07 đến 11-15", y) == "07-11-2026 đến 15-11-2026"
    assert convert("5,8 nghìn; 11.781 = 11.781", y) == "5.8 nghìn; 11,781 = 11,781"
    assert convert("fail 1/5 ngày", y) == "fail 1/5 ngày"
    assert convert("1,234,567 rows", y) == "1,234,567 rows"  # already en-US: unchanged
    md = "a 1.000.000 `TIMESTAMP '2026-11-29'` b\n```sql\nSELECT 1.5\n```\n"
    parts = split(md)
    assert parts[1] == "`TIMESTAMP '2026-11-29'`" and parts[3].startswith("```sql")
    assert leftovers("x 29/11 y 2026-01-02") == {
        "ISO date": ["2026-01-02"],
        "short date or fraction (d/m)": ["29/11"],
    }
    print("self-test ok")


def main() -> int:
    ap = argparse.ArgumentParser(description="Normalise numbers/dates in prose.")
    ap.add_argument("draft", nargs="?", type=Path)
    ap.add_argument(
        "--year",
        type=int,
        default=dt.date.today().year,
        help="year for range tails like 'đến 11-15'",
    )
    ap.add_argument("--check", action="store_true", help="only report leftovers")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        self_test()
        return 0
    if a.draft is None:
        ap.error("draft is required")
    md = a.draft.read_text()
    if not a.check:
        parts = split(md)
        md = "".join(p if i % 2 else convert(p, a.year) for i, p in enumerate(parts))
        a.draft.write_text(md)
    left = leftovers(md)
    for k, v in left.items():
        print(f"{k}: {v[:15]}")
    print("leftovers to review by hand" if left else "clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
