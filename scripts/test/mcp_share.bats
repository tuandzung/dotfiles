#!/usr/bin/env bats
# @file mcp_share.bats
# @brief Tests for scripts/lib/mcp_share.sh
# @description The probe and the backend are functions of the test: the
# backend only touches a file, and the probe succeeds once that file exists,
# so no test opens a port or starts a real server.

setup() {
  local scripts
  scripts="$(realpath "${BATS_TEST_DIRNAME}/..")"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/dybatpho/init.sh
  . "${scripts}/lib/dybatpho/init.sh" --modules lock
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/mcp_share.sh
  . "${scripts}/lib/mcp_share.sh"

  STATE="${BATS_TEST_TMPDIR}/state"
  UP="${BATS_TEST_TMPDIR}/up"
  STARTS="${BATS_TEST_TMPDIR}/starts"
  : > "${STARTS}"
}

# Succeeds once the backend has come up; waits the seconds it is given.
probe() {
  local wait="$1" i
  for ((i = 0; i <= wait * 10; i++)); do
    [[ -e "${UP}" ]] && return 0
    ((wait)) && sleep 0.1
  done
  return 1
}

# A backend that comes up and stays running until the test ends.
serve() {
  echo "start $*" >> "${STARTS}"
  : > "${UP}"
  sleep 30
}

# A backend that dies before it ever answers.
crash() {
  echo start >> "${STARTS}"
  return 1
}

teardown() {
  local pid_file="${STATE}/serve.pid"
  [[ -f "${pid_file}" ]] && kill "$(< "${pid_file}")" 2> /dev/null || true
}

@test "a backend that already answers is not started again" {
  : > "${UP}"
  run mcp_share::ensure_server "${STATE}" 2 probe serve
  [ "${status}" -eq 0 ]
  [ ! -s "${STARTS}" ]
}

@test "with none running, one backend is started and recorded" {
  run mcp_share::ensure_server "${STATE}" 3 probe serve
  [ "${status}" -eq 0 ]
  [ "$(wc -l < "${STARTS}")" -eq 1 ]
  [ -f "${STATE}/serve.pid" ]
  [ "$(< "${STARTS}")" = "start ${STATE}/serve.log" ]
  [ "$(stat -c %a "${STATE}")" = 700 ]
}

@test "a backend still starting (live pid, no answer yet) is not started twice" {
  mkdir -p "${STATE}"
  sleep 30 &
  echo "$!" > "${STATE}/serve.pid"
  run mcp_share::ensure_server "${STATE}" 0 probe serve
  [ "${status}" -eq 0 ]
  [ ! -s "${STARTS}" ]
}

@test "a backend that dies without answering fails the call" {
  run mcp_share::ensure_server "${STATE}" 1 probe crash
  [ "${status}" -eq 1 ]
}
