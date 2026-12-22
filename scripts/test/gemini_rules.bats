#!/usr/bin/env bats
# @file gemini_rules.bats
# @brief Keep the Gemini and Antigravity instruction files whole and under the cap
# @description
#   Antigravity truncates a rule file over 24,000 bytes without a word, so
#   `ai/all.md.tmpl` is split over GEMINI.md and config/AGENTS.md. Each part
#   must stay under the cap, and the two together must hold the whole text.

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  FIRST="${BATS_FILE_TMPDIR}/GEMINI.md"
  SECOND="${BATS_FILE_TMPDIR}/AGENTS.md"
  ALL="${BATS_FILE_TMPDIR}/all.md"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/private_dot_gemini/GEMINI.md.tmpl" > "${FIRST}"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/private_dot_gemini/config/AGENTS.md.tmpl" > "${SECOND}"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/.chezmoitemplates/ai/all.md.tmpl" > "${ALL}"
  export FIRST SECOND ALL
}

@test "each part stays under Antigravity's 24,000-byte cap" {
  local file size
  for file in "${FIRST}" "${SECOND}"; do
    size="$(wc -c < "${file}")"
    echo "${file}: ${size} bytes"
    [ "${size}" -gt 0 ]
    [ "${size}" -lt 24000 ]
  done
}

@test "the two parts hold every line of all.md in order" {
  # Blank lines may differ at the seam; the import line is the only addition.
  diff <(grep -v '^$' "${ALL}") \
    <(cat "${FIRST}" "${SECOND}" | grep -v -e '^$' -e '^@\./config/AGENTS\.md$')
}

@test "GEMINI.md ends by importing the second part, for Gemini CLI" {
  [ "$(tail -n 1 "${FIRST}")" = "@./config/AGENTS.md" ]
}
