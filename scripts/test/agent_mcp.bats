#!/usr/bin/env bats
# @file agent_mcp.bats
# @brief Tests for scripts/lib/agent_mcp.sh
# @description `claude`, `gemini` and `codex` are stubs that log their
# arguments (and Claude's config dir), so no test touches a real agent's
# settings. A stub fails `add` when `<name>.rc` holds a status.

setup() {
  local scripts
  scripts="$(realpath "${BATS_TEST_DIRNAME}/..")"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/dybatpho/init.sh
  . "${scripts}/lib/dybatpho/init.sh" --modules json
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/agent_mcp.sh
  . "${scripts}/lib/agent_mcp.sh"

  export STUB_DIR="${BATS_TEST_TMPDIR}"
  mkdir -p "${STUB_DIR}/bin" "${STUB_DIR}/c1" "${STUB_DIR}/c2"
  local agent
  for agent in claude gemini codex; do
    cat > "${STUB_DIR}/bin/${agent}" << 'EOF'
#!/usr/bin/env bash
agent="${0##*/}"
[[ "${agent}" == claude ]] && agent+="@$(basename "${CLAUDE_CONFIG_DIR-unset}")"
echo "${agent} $*" >> "${STUB_DIR}/calls.log"
agent="${0##*/}"
[[ "$2" == add && -f "${STUB_DIR}/${agent}.rc" ]] && exit "$(< "${STUB_DIR}/${agent}.rc")"
exit 0
EOF
    chmod +x "${STUB_DIR}/bin/${agent}"
  done
  # Only the stubs and jq: a real agent elsewhere on PATH must not be found.
  ln -s "$(command -v jq)" "${STUB_DIR}/bin/jq"
  PATH="${STUB_DIR}/bin:/bin"
  unset CLAUDE_CONFIG_DIR
  SERVERS='{"laya":{"command":"/x/laya-mcp","args":["a b","c"],"env":{"K":"v=1"}}}'
}

calls() {
  cat "${STUB_DIR}/calls.log"
}

@test "each installed agent gets the server removed, then added with its own syntax" {
  run agent_mcp::register "${SERVERS}" "${STUB_DIR}/c1" "${STUB_DIR}/c2"
  [ "${status}" -eq 0 ]
  [ "$(calls)" = "claude@c1 mcp remove laya -s user
claude@c1 mcp add -s user laya -e K=v=1 -- /x/laya-mcp a b c
claude@c2 mcp remove laya -s user
claude@c2 mcp add -s user laya -e K=v=1 -- /x/laya-mcp a b c
gemini mcp remove -s user laya
gemini mcp add -s user -e K=v=1 laya /x/laya-mcp a b c
codex mcp remove laya
codex mcp add laya --env K=v=1 -- /x/laya-mcp a b c" ]
}

@test "an argument with a space reaches the agent as one argument" {
  rm "${STUB_DIR}/bin/gemini" "${STUB_DIR}/bin/codex"
  cat > "${STUB_DIR}/bin/claude" << 'EOF'
#!/usr/bin/env bash
[[ "$1 $2" == "mcp add" ]] && printf '%s\n' "$@" > "${STUB_DIR}/argv"
exit 0
EOF
  run agent_mcp::register "${SERVERS}" "${STUB_DIR}/c1"
  [ "${status}" -eq 0 ]
  [ "$(tail -n 3 "${STUB_DIR}/argv")" = "/x/laya-mcp
a b
c" ]
}

@test "an agent that is not installed and a config dir that does not exist are skipped" {
  rm "${STUB_DIR}/bin/gemini" "${STUB_DIR}/bin/codex"
  run agent_mcp::register "${SERVERS}" "${STUB_DIR}/missing" "${STUB_DIR}/c2"
  [ "${status}" -eq 0 ]
  [ "$(calls | cut -d' ' -f1 | sort -u)" = "claude@c2" ]
}

@test "a failed add is reported, and the other agents still run" {
  echo 1 > "${STUB_DIR}/gemini.rc"
  run agent_mcp::register "${SERVERS}" "${STUB_DIR}/c1"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Gemini did not take MCP server laya"* ]]
  calls | grep -q '^codex mcp add laya'
}

@test "no env and no args give a bare command" {
  rm "${STUB_DIR}/bin/claude" "${STUB_DIR}/bin/gemini"
  run agent_mcp::register '{"t":{"command":"/bin/t"}}'
  [ "${status}" -eq 0 ]
  [ "$(calls | tail -n 1)" = "codex mcp add t -- /bin/t" ]
}

@test "a server without a command is skipped and fails the call" {
  run agent_mcp::register '{"t":{"args":["x"]}}' "${STUB_DIR}/c1"
  [ "${status}" -eq 1 ]
  [ ! -e "${STUB_DIR}/calls.log" ]
}

@test "an empty map or input that is not JSON registers nothing and fails" {
  run agent_mcp::register '{}' "${STUB_DIR}/c1"
  [ "${status}" -eq 1 ]
  run agent_mcp::register 'nope' "${STUB_DIR}/c1"
  [ "${status}" -eq 1 ]
  [ ! -e "${STUB_DIR}/calls.log" ]
}

@test "the home config dir is registered with CLAUDE_CONFIG_DIR unset, whatever the shell exports" {
  rm "${STUB_DIR}/bin/gemini" "${STUB_DIR}/bin/codex"
  export HOME="${STUB_DIR}/home"
  mkdir -p "${HOME}/.claude"
  export CLAUDE_CONFIG_DIR="${STUB_DIR}/c2"
  run agent_mcp::register "${SERVERS}" "${HOME}/.claude" "${STUB_DIR}/c1"
  [ "${status}" -eq 0 ]
  [ "$(calls | cut -d' ' -f1-3 | sort -u)" = "claude@c1 mcp add
claude@c1 mcp remove
claude@unset mcp add
claude@unset mcp remove" ]
}
