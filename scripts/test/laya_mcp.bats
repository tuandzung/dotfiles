#!/usr/bin/env bats
# @file laya_mcp.bats
# @brief Tests for scripts/lib/laya_mcp.sh
# @description `laya-serve` and `laya-mcp-server` are stubs on a PATH that
# leaves out the real laya: the server stub listens with python's http.server
# on a free loopback port, and the MCP stub prints the environment it was
# started with, so no test loads a checkpoint.

bats_require_minimum_version 1.5.0

setup() {
  local scripts
  scripts="$(realpath "${BATS_TEST_DIRNAME}/..")"
  STUBS="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${STUBS}"
  cat > "${STUBS}/laya-mcp-server" << 'EOF'
#!/usr/bin/env bash
echo "base=${LAYA_BASE_URL-} preload=${LAYA_PRELOAD-}"
EOF
  cat > "${STUBS}/laya-serve" << 'EOF'
#!/usr/bin/env bash
echo "host=${LAYA_HOST} port=${LAYA_PORT} preload=${LAYA_PRELOAD} idle=${LAYA_IDLE_UNLOAD_SECONDS}"
exec python3 -m http.server "${LAYA_PORT}" --bind "${LAYA_HOST}"
EOF
  chmod +x "${STUBS}/laya-mcp-server" "${STUBS}/laya-serve"
  # The launcher as an agent starts it, written to a file: `bash -c` would
  # leave BASH_SOURCE empty.
  LAUNCHER="${BATS_TEST_TMPDIR}/laya-mcp"
  cat > "${LAUNCHER}" << EOF
#!/usr/bin/env bash
. "${scripts}/lib/dybatpho/init.sh" --modules network lock
. "${scripts}/lib/mcp_share.sh"
. "${scripts}/lib/laya_mcp.sh"
laya_mcp::main
EOF
  export LAYA_MCP_STATE_DIR="${BATS_TEST_TMPDIR}/state"
  LAYA_SHARED_PORT="$(python3 -c 'import socket; s = socket.socket()
s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  export LAYA_SHARED_PORT LAYA_MCP_WAIT=10
}

teardown() {
  local pid_file="${LAYA_MCP_STATE_DIR}/serve.pid"
  [[ -f "${pid_file}" ]] && kill "$(< "${pid_file}")" 2> /dev/null || true
}

# Run laya_mcp::main in a fresh bash, with PATH limited to the stubs and the
# system directories, as an agent would start the launcher.
run_main() {
  run --separate-stderr env PATH="$1" bash "${LAUNCHER}"
}

@test "main starts one shared laya-serve and answers from it in remote mode" {
  run_main "${STUBS}:/usr/bin:/bin"
  [ "${status}" -eq 0 ]
  [ "${output}" = "base=http://127.0.0.1:${LAYA_SHARED_PORT} preload=" ]
  grep -qx "host=127.0.0.1 port=${LAYA_SHARED_PORT} preload=0 idle=900" "${LAYA_MCP_STATE_DIR}/serve.log"
}

@test "a second session reuses the running server" {
  run_main "${STUBS}:/usr/bin:/bin"
  local first
  first="$(< "${LAYA_MCP_STATE_DIR}/serve.pid")"
  run_main "${STUBS}:/usr/bin:/bin"
  [ "${status}" -eq 0 ]
  [ "$(< "${LAYA_MCP_STATE_DIR}/serve.pid")" = "${first}" ]
  [ "$(grep -c '^host=' "${LAYA_MCP_STATE_DIR}/serve.log")" -eq 1 ]
}

@test "without laya-serve or a listener it falls back to a lazy in-process router" {
  rm "${STUBS}/laya-serve"
  run_main "${STUBS}:/usr/bin:/bin"
  [ "${status}" -eq 0 ]
  [ "${output}" = "base= preload=0" ]
  [[ "${stderr}" == *"answering in-process"* ]]
}
