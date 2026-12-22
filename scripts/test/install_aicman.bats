#!/usr/bin/env bats
# @file install_aicman.bats
# @brief Tests for .chezmoiscripts/run_onchange_after_05-install-aicman.sh.tmpl
# @description
#   Renders the hook once and runs it with a stub `aicman`, so no test touches
#   a real Harness home.

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  HOOK="${BATS_FILE_TMPDIR}/install-aicman.sh"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/.chezmoiscripts/run_onchange_after_05-install-aicman.sh.tmpl" > "${HOOK}"
  export HOOK
}

setup() {
  export CALLS="${BATS_TEST_TMPDIR}/calls.log"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin"
}

stub_aicman() {
  printf '#!/bin/sh\necho "$*" >> "%s"\nexit %s\n' "${CALLS}" "$1" > "${BATS_TEST_TMPDIR}/bin/aicman"
  chmod +x "${BATS_TEST_TMPDIR}/bin/aicman"
}

@test "the hook reruns when the rendered aicman config changes" {
  run grep -E '^# config=[0-9a-f]{64}$' "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "the hook runs a plain aicman install, never --adopt" {
  stub_aicman 0
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${CALLS}")" = "install" ]
}

@test "a failing aicman install fails the hook" {
  stub_aicman 1
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
}

@test "without aicman the hook warns and succeeds" {
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"aicman is not installed"* ]]
}
