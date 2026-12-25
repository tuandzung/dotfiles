#!/usr/bin/env bats
# @file lsp_share.bats
# @brief Tests for scripts/lib/lsp_share.sh
# @description `lspmux` and the language servers are stubs under a throwaway
# HOME. The lspmux stub writes its pid to a plain file where the real one
# binds a socket, because an agent's sandbox refuses unix sockets, and its
# client prints the command line it was given. The server gets none of the
# caller's variables, so a test steers the stub by editing it.

bats_require_minimum_version 1.5.0

setup() {
  local scripts
  scripts="$(realpath "${BATS_TEST_DIRNAME}/..")"
  HOME="$(realpath "${BATS_TEST_TMPDIR}")/home"
  STUBS="${HOME}/bin"
  MASON="${HOME}/.local/share/nvim/mason/bin"
  STATE="${HOME}/.local/state/lsp-share"
  mkdir -p "${STUBS}" "${MASON}"
  export HOME LSP_SHARE_WAIT=5
  unset VIRTUAL_ENV

  cat > "${STUBS}/lspmux" << 'EOF'
#!/usr/bin/env bash
socket="${HOME}/.local/state/lsp-share/lspmux.sock"
case "$1" in
  config) printf '%s: Unix(\n    "%s",\n),\n' listen "${socket}" connect "${socket}" ;;
  status) [[ -f "${socket}" ]] && kill -0 "$(< "${socket}")" ;;
  server)
    echo start
    echo "$$" >> "${HOME}/starts"
    env
    echo "$$" > "${socket}"
    while :; do sleep 0.2; done
    ;;
  client) echo "$@" ;;
esac
EOF
  local name
  for name in "${STUBS}/on-path" "${STUBS}/both" "${MASON}/both" \
    "${MASON}/pyright-langserver"; do
    # shellcheck disable=SC2016 # expanded by the stub
    printf '#!/usr/bin/env bash\necho "direct $0 $*"\n' > "${name}"
  done

  # The launcher as neovim starts it: a file, called by its path.
  LAUNCHER="${STUBS}/lsp-share"
  cat > "${LAUNCHER}" << EOF
#!/usr/bin/env bash
. "${scripts}/lib/dybatpho/init.sh" --modules lock
dybatpho::register_common_handlers
. "${scripts}/lib/mcp_share.sh"
. "${scripts}/lib/lsp_share.sh"
lsp_share::main "\$0" "\$@"
EOF
  chmod +x "${STUBS}"/* "${MASON}"/*
  # Only the stubs, the system directories and the bash that runs the test.
  TEST_PATH="${STUBS}:$(dirname "${BASH}"):/usr/bin:/bin"
}

teardown() {
  # Every server started, also one too many: it would hold up bats.
  local pid
  [[ -f "${HOME}/starts" ]] || return 0
  while read -r pid; do
    kill "${pid}" 2> /dev/null || true
  done < "${HOME}/starts"
}

need_ps() {
  ps -o args= -p "$$" &> /dev/null || skip "the sandbox hides processes"
}

share() {
  run --separate-stderr env PATH="${TEST_PATH}" "$@"
}

@test "a server runs through lspmux, and stdout carries nothing else" {
  share "${LAUNCHER}" on-path --stdio "two words"
  [ "${status}" -eq 0 ]
  [ "${output}" = "client --server-path ${STUBS}/on-path -- --stdio two words" ]
  [ "${stderr}" = "" ]
}

@test "the directory of the socket is for the owner only, also when it was not" {
  mkdir -p "${STATE}"
  chmod 755 "${STATE}"
  share "${LAUNCHER}" on-path
  [ -f "${STATE}/lspmux.sock" ]
  [ -n "$(find "${STATE}" -maxdepth 0 -perm 700)" ]
}

@test "language servers get nothing of the caller's PATH and variables, and find Mason first" {
  share PATH="${HOME}/project/bin:${TEST_PATH}" PROJECT_TOKEN=leak \
    VIRTUAL_ENV="${HOME}/venv" LANG=C.UTF-8 TMPDIR="${HOME}" "${LAUNCHER}" on-path
  [ "${output}" = "client --server-path ${STUBS}/on-path --" ]
  grep -q "^PATH=${MASON}:${HOME}/.local/bin:.*:/usr/bin:" "${STATE}/serve.log"
  grep -qx "HOME=${HOME}" "${STATE}/serve.log"
  grep -qx "LANG=C.UTF-8" "${STATE}/serve.log"
  run ! grep -E "project/bin|${STUBS}:|PROJECT_TOKEN|VIRTUAL_ENV|LSP_SHARE|TMPDIR" "${STATE}/serve.log"
}

@test "a second call reuses the running lspmux server" {
  share "${LAUNCHER}" on-path
  share "${LAUNCHER}" both
  [ "${status}" -eq 0 ]
  [ "${output}" = "client --server-path ${MASON}/both --" ]
  [ "$(grep -c . "${HOME}/starts")" -eq 1 ]
}

@test "calls at the same time start one lspmux server" {
  local i
  for i in 1 2 3; do
    env PATH="${TEST_PATH}" "${LAUNCHER}" on-path > "${HOME}/out${i}" 2> /dev/null 3>&- &
  done
  wait
  [ "$(cat "${HOME}"/out? | grep -c '^client ')" -eq 3 ]
  [ "$(grep -c . "${HOME}/starts")" -eq 1 ]
}

@test "a socket and a pid left by an earlier boot do not stop a new server" {
  need_ps
  mkdir -p "${STATE}"
  echo 99999999 > "${STATE}/lspmux.sock"
  # Alive, and not lspmux: this test.
  echo "$$" > "${STATE}/serve.pid"
  share "${LAUNCHER}" on-path
  [ "${output}" = "client --server-path ${STUBS}/on-path --" ]
  [ "$(< "${STATE}/serve.pid")" != "$$" ]
}

@test "a pid that is still the launcher is waited for, not replaced" {
  need_ps
  mkdir -p "${STATE}"
  # What the server looks like until its exec.
  bash -c 'sleep 30; :' "${LAUNCHER}" on-path 3>&- &
  local launcher_pid=$!
  echo "${launcher_pid}" > "${STATE}/serve.pid"
  share LSP_SHARE_WAIT=1 "${LAUNCHER}" on-path
  kill "${launcher_pid}"
  [ "${output}" = "direct ${STUBS}/on-path " ]
  [ "$(< "${STATE}/serve.pid")" = "${launcher_pid}" ]
  [ ! -e "${STATE}/serve.log" ]
}

@test "the log of an earlier server is not kept" {
  mkdir -p "${STATE}"
  echo old > "${STATE}/serve.log"
  share "${LAUNCHER}" on-path
  grep -q '^start' "${STATE}/serve.log"
  run ! grep -x old "${STATE}/serve.log"
}

@test "a state path that is a file does not stop the server" {
  mkdir -p "${STATE%/*}"
  touch "${STATE}"
  share "${LAUNCHER}" on-path --stdio
  [ "${status}" -eq 0 ]
  [ "${output}" = "direct ${STUBS}/on-path --stdio" ]
}

# From here on the stub's `status` records its pid and never answers.
hang() {
  # shellcheck disable=SC2016 # expanded by the stub
  sed -i.bak 's|^  status)|&\n    echo "$$" >> "${HOME}/asked"\n    exec sleep 30\n    ;;\n  unused)|' "${STUBS}/lspmux"
}

# Something left behind with the caller's stdio would also hold up `run`, for
# the 30 seconds of the stub.
nothing_asks() {
  local pid
  while read -r pid; do
    run ! kill -0 "${pid}"
  done < "${HOME}/asked"
}

@test "a running lspmux that does not answer costs one wait and leaves nothing behind" {
  share "${LAUNCHER}" on-path
  hang
  local start="${SECONDS}"
  share LSP_SHARE_WAIT=2 "${LAUNCHER}" on-path --stdio
  ((SECONDS - start <= 4))
  [ "${output}" = "direct ${STUBS}/on-path --stdio" ]
  nothing_asks
  [ "$(grep -c . "${HOME}/asked")" -eq 1 ]
  [ "$(grep -c . "${HOME}/starts")" -eq 1 ]
}

@test "an lspmux of someone else that does not answer costs one wait, and none is started" {
  hang
  local start="${SECONDS}"
  share LSP_SHARE_WAIT=2 "${LAUNCHER}" on-path --stdio
  ((SECONDS - start <= 4))
  [ "${output}" = "direct ${STUBS}/on-path --stdio" ]
  nothing_asks
  [ ! -e "${STATE}/serve.log" ]
}

@test "without lspmux the server runs directly" {
  rm "${STUBS}/lspmux"
  share "${LAUNCHER}" on-path --stdio
  [ "${status}" -eq 0 ]
  [ "${output}" = "direct ${STUBS}/on-path --stdio" ]
  [[ "${stderr}" == *"running it directly"* ]]
}

@test "when lspmux does not come up the server runs directly" {
  sed -i.bak 's/^  server)/&\n    exit 1/' "${STUBS}/lspmux"
  share LSP_SHARE_WAIT=1 "${LAUNCHER}" on-path --stdio
  [ "${status}" -eq 0 ]
  [ "${output}" = "direct ${STUBS}/on-path --stdio" ]
}

@test "lspmux without its config is never started: it would listen on TCP" {
  cp "${STUBS}/lspmux" "${HOME}/lspmux"
  local key
  for key in listen connect; do
    # The other key still names the socket.
    sed "s| ${key} \"[^\"]*\"| ${key} /default|" "${HOME}/lspmux" > "${STUBS}/lspmux"
    run ! cmp -s "${HOME}/lspmux" "${STUBS}/lspmux"
    share "${LAUNCHER}" on-path
    [ "${output}" = "direct ${STUBS}/on-path " ]
    [ ! -e "${STATE}/serve.log" ]
  done
}

@test "pyright runs directly in a virtual environment, and shared outside one" {
  share VIRTUAL_ENV="${HOME}/venv" "${LAUNCHER}" pyright-langserver --stdio
  [ "${output}" = "direct ${MASON}/pyright-langserver --stdio" ]
  share "${LAUNCHER}" pyright-langserver --stdio
  [ "${output}" = "client --server-path ${MASON}/pyright-langserver -- --stdio" ]
}

@test "a link to the launcher runs the server of its own name" {
  mkdir "${HOME}/links"
  ln -s "${LAUNCHER}" "${HOME}/links/both"
  share "${HOME}/links/both" on-path --flag
  [ "${output}" = "client --server-path ${MASON}/both -- on-path --flag" ]
}

@test "a path skips Mason, and lspmux always gets an absolute one" {
  share "${LAUNCHER}" "${STUBS}/both" --stdio
  [ "${output}" = "client --server-path ${STUBS}/both -- --stdio" ]
  cd "${HOME}"
  share "${LAUNCHER}" bin/both
  [ "${output}" = "client --server-path ${STUBS}/both --" ]
  share PATH="bin:$(dirname "${BASH}"):/usr/bin:/bin" "${LAUNCHER}" on-path
  [ "${output}" = "client --server-path ${STUBS}/on-path --" ]
}

@test "a missing server fails with 127 and one line on stderr" {
  run -127 --separate-stderr env PATH="${TEST_PATH}" "${LAUNCHER}" no-such-server
  [ "${output}" = "" ]
  [ "${#stderr_lines[@]}" -eq 1 ]
  [[ "${stderr}" == *"no-such-server"* ]]
}

@test "the launcher never resolves to itself or to a link to it" {
  ln -s "${LAUNCHER}" "${STUBS}/loop"
  run -127 --separate-stderr env PATH="${TEST_PATH}" "${STUBS}/loop"
  run -127 --separate-stderr env PATH="${TEST_PATH}" "${LAUNCHER}" loop
  run -127 --separate-stderr env PATH="${TEST_PATH}" "${LAUNCHER}" lsp-share
  run -127 --separate-stderr env PATH="${TEST_PATH}" "${LAUNCHER}" "${STUBS}/loop"
}
