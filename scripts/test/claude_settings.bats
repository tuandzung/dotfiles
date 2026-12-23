#!/usr/bin/env bats
# @file claude_settings.bats
# @brief Tests for the deny rules in the rendered Claude settings
# @description
#   Renders both Claude settings templates, and the Antigravity guard that reads
#   the same deny list, through a scratch source tree: the settings glob
#   .git/modules, which fails in a worktree, where .git is a file.

bats_require_minimum_version 1.5.0

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  TREE="$(realpath "${BATS_FILE_TMPDIR}")/tree"
  export TREE
  mkdir -p "${TREE}/.git/modules"
  cp "${root}/.chezmoiroot" "${TREE}/"
  ln -s "${root}/home" "${TREE}/home"
  ln -s "${root}/scripts" "${TREE}/scripts"
  render private_dot_claude/settings.json.tmpl > "${BATS_FILE_TMPDIR}/personal.json"
  render Working/Enterprise/TCV/private_dot_claude/settings.json.tmpl > "${BATS_FILE_TMPDIR}/tcv.json"
  render private_dot_gemini/config/hooks/executable_guard.sh.tmpl > "${BATS_FILE_TMPDIR}/guard.sh"
}

render() {
  chezmoi execute-template --source "${TREE}" --file "${TREE}/home/$1"
}

# Claude reads `**/x` in user settings as below the working directory only, and
# its sandbox ignores `//**/x`: each covers what the other misses.
@test "claude settings: a path denied at any depth is denied on the whole disk too" {
  local file name kind
  for file in personal tcv; do
    for name in 'secrets/data/**' .env .envrc; do
      for kind in Read Edit; do
        jq -e --arg near "${kind}(**/${name})" --arg far "${kind}(//**/${name})" \
          '.permissions.deny | (index($near) != null) and (index($far) != null)' \
          "${BATS_FILE_TMPDIR}/${file}.json"
      done
    done
    run jq -r '.permissions.deny | . as $all | .[]
      | select(test("^(Read|Edit)\\(\\*\\*/")) | sub("\\("; "(//")
      | select(. as $far | $all | index($far) | not)' "${BATS_FILE_TMPDIR}/${file}.json"
    [ "${status}" -eq 0 ]
    [ -z "${output}" ]
  done
}

# `**/*.age` makes the sandbox mount every match, past what bwrap accepts.
@test "claude settings: the .age rule stays in the form the sandbox does not expand" {
  local file
  for file in personal tcv; do
    jq -e '.permissions.deny
      | (index("Read(*.age)") != null) and (index("Read(//**/*.age)") != null)
        and (index("Read(**/*.age)") == null)' "${BATS_FILE_TMPDIR}/${file}.json"
  done
}

@test "claude settings: the guard reads a whole-disk rule as an absolute path" {
  run grep -n "^  '//" "${BATS_FILE_TMPDIR}/guard.sh"
  [ "${status}" -eq 1 ]
  grep -qF "'/*/.envrc'" "${BATS_FILE_TMPDIR}/guard.sh"
}
