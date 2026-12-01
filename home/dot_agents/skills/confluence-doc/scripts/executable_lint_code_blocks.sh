#!/usr/bin/env bash
# @file lint_code_blocks.sh
# @brief Lint every fenced code block of a markdown draft
# @description Extracts each fenced block and lints it by language:
#   python/py with ruff, sql with sqlfluff, bash/sh/shell with `shellcheck`,
#   json with jq. Other languages are listed as skipped. ruff and sqlfluff read
#   only ruff.toml and sqlfluff.cfg next to this script, never a config from the
#   working directory, and come from PATH when they run, else from `uvx`.
#   Prints one status line per block and a summary; exits 1 if any block fails.
#
#   lint_code_blocks.sh [--sql-dialect ansi] draft.md   (options first)
#   lint_code_blocks.sh --self-test
#
#   The library is found through DYBATPHO_INIT, default
#   ~/Dotfiles/scripts/lib/dybatpho/init.sh.
DYBATPHO_INIT="${DYBATPHO_INIT:-${HOME}/Dotfiles/scripts/lib/dybatpho/init.sh}"
if [[ ! -r "${DYBATPHO_INIT}" ]]; then
  printf 'dybatpho not found at %s; set DYBATPHO_INIT\n' "${DYBATPHO_INIT}" >&2
  exit 1
fi
# shellcheck source=/dev/null
. "${DYBATPHO_INIT}" --modules cli json
dybatpho::register_common_handlers

VERSION="1.1.0"
CONFIG_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# @description Print the first working command for a linter, one word per line.
#   A binary on PATH can be a broken shim (a mason wrapper without its module),
#   so each candidate must answer `--version` before it is chosen.
# @arg $1 string Linter name: ruff, sqlfluff or shellcheck
# @stdout The command words, one per line
# @exitcode 1 No working command
function _tool {
  local name
  dybatpho::expect_args name -- "$@"
  if command -v "${name}" > /dev/null && "${name}" --version &> /dev/null; then
    dybatpho::print "${name}"
    return 0
  fi
  if [[ "${name}" == ruff || "${name}" == sqlfluff ]] && command -v uvx > /dev/null \
    && uvx "${name}" --version &> /dev/null; then
    printf '%s\n' uvx "${name}"
    return 0
  fi
  return 1
}

# @description Split a draft's fenced blocks into files under a directory and
#   write a tab-separated manifest: number, line, language, file (empty file
#   for a language this script does not lint).
# @arg $1 string Markdown draft
# @arg $2 string Output directory
# @stdout Nothing; writes <dir>/manifest.tsv and <dir>/block_NNN.<ext>
function _extract {
  local draft dir
  dybatpho::expect_args draft dir -- "$@"
  awk -v dir="${dir}" '
    BEGIN { n = 0; inside = 0 }
    !inside && /^```/ {
      n++; inside = 1; start = NR + 1
      lang = tolower(substr($0, 4)); sub(/[^a-z0-9+_-].*$/, "", lang)
      ext = ""
      if (lang == "python" || lang == "py") ext = "py"
      else if (lang == "sql") ext = "sql"
      else if (lang == "bash" || lang == "sh" || lang == "shell") ext = "sh"
      else if (lang == "json") ext = "json"
      file = (ext == "") ? "" : sprintf("%s/block_%03d.%s", dir, n, ext)
      if (file != "") printf "" > file
      printf "%d\t%d\t%s\t%s\n", n, NR, (lang == "" ? "none" : lang), file > (dir "/manifest.tsv")
      next
    }
    inside && /^```[[:space:]]*$/ { inside = 0; if (file != "") close(file); next }
    inside && file != "" { print > file }
  ' "${draft}"
  touch "${dir}/manifest.tsv"
}

# @description Lint one extracted block file, choosing the linter by extension.
# @arg $1 string Block file
# @arg $2 string SQL dialect
# @stdout The linter's findings when it fails
# @exitcode 0 Clean
# @exitcode 1 Findings, or no working linter
function _lint_file {
  local file dialect
  dybatpho::expect_args file dialect -- "$@"
  local ext="${file##*.}" linter found
  local -a args cmd
  case "${ext}" in
    json)
      dybatpho::json_valid "$(< "${file}")" && return 0
      dybatpho::print "invalid JSON"
      return 1
      ;;
    py) linter=ruff args=(check --config "${CONFIG_DIR}/ruff.toml" --quiet) ;;
    sql)
      linter=sqlfluff
      args=(lint --ignore-local-config --config "${CONFIG_DIR}/sqlfluff.cfg"
        --dialect "${dialect}" --nocolor)
      ;;
    sh) linter=shellcheck args=(--shell=bash) ;;
    *) dybatpho::die "unexpected block extension: ${ext}" ;;
  esac
  if ! found=$(_tool "${linter}"); then
    dybatpho::print "no working ${linter} (PATH or uvx)"
    return 1
  fi
  mapfile -t cmd <<< "${found}"
  ${cmd[@]+"${cmd[@]}"} ${args[@]+"${args[@]}"} "${file}" 2>&1
}

# @description Lint every block of a draft and print one line per block.
# @arg $1 string Markdown draft
# @arg $2 string SQL dialect
# @stdout Status lines (ok, FAIL, skip) and a summary
# @exitcode 0 Every linted block is clean
# @exitcode 1 At least one block failed
function _lint_draft {
  local draft dialect
  dybatpho::expect_args draft dialect -- "$@"
  dybatpho::is file "${draft}" || dybatpho::die "Not a file: ${draft}"
  local dir
  dybatpho::create_temp_dir dir "codeblocks"
  _extract "${draft}" "${dir}"
  local n line lang file out total=0 failed=0 skipped=0
  while IFS=$'\t' read -r n line lang file || [[ -n "${n:-}" ]]; do
    total=$((total + 1))
    if [[ -z "${file}" ]]; then
      skipped=$((skipped + 1))
      dybatpho::print "skip  block ${n} (line ${line}, lang=${lang})"
      continue
    fi
    if out=$(_lint_file "${file}" "${dialect}"); then
      dybatpho::print "ok    block ${n} (line ${line}, ${lang})"
    else
      failed=$((failed + 1))
      dybatpho::print "FAIL  block ${n} (line ${line}, ${lang})"
      dybatpho::print "${out}" | sed 's/^/      /'
    fi
  done < "${dir}/manifest.tsv"
  dybatpho::print "blocks=${total} failed=${failed} skipped=${skipped}"
  ((failed == 0))
}

# @description Check that ruff and sqlfluff load this skill's configs: each
#   sample is clean under the linters' defaults and fails only under ours.
# @arg $1 string Scratch directory
# @exitcode 0 Both configs took effect
function _self_test_configs {
  local dir
  dybatpho::expect_args dir -- "$@"
  printf 'select a\nfrom t\n' > "${dir}/case.sql"
  printf 'import sys\nimport os\n\nprint(sys, os)\n' > "${dir}/order.py"
  local name
  for name in case.sql order.py; do
    if _lint_file "${dir}/${name}" ansi > /dev/null; then
      dybatpho::die "${name} passed: config in ${CONFIG_DIR} not loaded"
    fi
  done
}

# @description Check extraction and every linter path on a small draft.
# @noargs
# @exitcode 0 All checks passed
function _self_test {
  local dir draft
  dybatpho::create_temp_dir dir "selftest"
  draft="${dir}/draft.md"
  cat > "${draft}" << 'EOF'
# t

```python
import os
```

```sql
SELECT a
FROM t
```

```json
{"a": 1}
```

```text
free text
```

```sh
echo "$1"
```
EOF
  local -a rows
  _extract "${draft}" "${dir}"
  mapfile -t rows < "${dir}/manifest.tsv"
  [[ "${#rows[@]}" == 5 ]] || dybatpho::die "expected 5 blocks, got ${#rows[@]}"
  [[ "${rows[3]}" == $'4\t16\ttext\t' ]] || dybatpho::die "text block not skipped: ${rows[3]}"
  [[ "$(< "${dir}/block_002.sql")" == $'SELECT a\nFROM t' ]] || dybatpho::die "sql block content"

  local good="${dir}/good" bad="${dir}/bad"
  mkdir -p "${good}" "${bad}"
  printf '{"a": 1}\n' > "${good}/x.json"
  printf '{bad\n' > "${bad}/x.json"
  printf 'print(1)\n' > "${good}/x.py"
  printf 'import os\n' > "${bad}/x.py"
  # an alias right before ON: a select-clause spacing rule once glued them
  printf 'SELECT a.x\nFROM t AS a\nINNER JOIN u AS b ON a.id = b.id\n' > "${good}/x.sql"
  printf 'SELECT  a ,b\nFROM t\n' > "${bad}/x.sql"
  # shellcheck disable=SC2016 # literal shell code for the linter, not to expand
  printf 'echo "$1"\n' > "${good}/x.sh"
  # shellcheck disable=SC2016 # literal shell code for the linter, not to expand
  printf 'echo $1\n' > "${bad}/x.sh"
  local ext
  for ext in json py sql sh; do
    _lint_file "${good}/x.${ext}" ansi > /dev/null || dybatpho::die "clean .${ext} reported as failing"
    if _lint_file "${bad}/x.${ext}" ansi > /dev/null; then
      dybatpho::die "broken .${ext} reported as clean"
    fi
  done
  _self_test_configs "${dir}"
  if _lint_draft "${draft}" ansi > /dev/null; then
    dybatpho::die "draft with an unused import passed"
  fi
  dybatpho::print "self-test ok"
}

# @description Run the self-test or lint the given draft.
# @noargs
function _main {
  if dybatpho::is true "${SELF_TEST}"; then
    _self_test
    return
  fi
  [[ -n "${DRAFT:-}" ]] || dybatpho::die "A draft is required (or --self-test)"
  # a failing block is an expected result, not a crash: exit 1 without the
  # error handler's stack trace
  _lint_draft "${DRAFT}" "${SQL_DIALECT}" || exit 1
}

# @description Spec of the command line.
# @noargs
function _spec {
  dybatpho::opts::setup "Lint fenced code blocks of a markdown draft" ARGS action:"_main"
  dybatpho::opts::arg "Markdown draft to lint" DRAFT required:false
  dybatpho::opts::param "SQL dialect for sqlfluff" SQL_DIALECT --sql-dialect init:="trino"
  dybatpho::opts::flag "Run the built-in checks" SELF_TEST --self-test on:true off:false init:="false"
  dybatpho::opts::disp "Show version" --version action:"dybatpho::print ${VERSION}"
  dybatpho::opts::disp "Show help" --help -h action:"dybatpho::generate_help _spec"
}

dybatpho::generate_from_spec _spec "$@"
