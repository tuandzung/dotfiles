#!/usr/bin/env bats
# @file aicman_config.bats
# @brief Tests for home/dot_config/aicman/config.yaml.tmpl
# @description
#   Renders the aicman config once. `contexts` must hold the relocated Harness
#   homes (aicman ADR-0004) as {harness, home} entries, one per mise env var
#   that moves a home, and nothing in the old string-list shape.

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  command -v yq > /dev/null || skip "yq is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  CONFIG="${BATS_FILE_TMPDIR}/config.yaml"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/dot_config/aicman/config.yaml.tmpl" > "${CONFIG}"
  export CONFIG
}

@test "contexts holds only {harness, home} entries" {
  run yq -r '.contexts[] | select((has("harness") and has("home")) | not)' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "contexts lists the TCV Claude home" {
  run yq -r '.contexts[] | select(.harness == "claude") | .home' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"~/Working/Enterprise/TCV/.claude"* ]]
}

@test "every context names an aicman Harness and an absolute home" {
  run yq -r '.contexts[] | select((.harness | test("^(claude|codex|gemini|opencode|antigravity)$") | not)
    or (.home | test("^(/|~/)") | not)) | .harness' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}
