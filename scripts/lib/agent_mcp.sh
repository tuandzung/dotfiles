# @file agent_mcp.sh
# @brief Register MCP servers into every installed agent through its own CLI
# @description Each agent keeps its MCP servers in a settings file it also
# writes itself (`~/.claude.json`, `~/.gemini/settings.json`,
# `~/.codex/config.toml`), so templating those files would fight the agent.
# Instead each server of the `mcp:` map in `ai-data.yaml.tmpl` is removed and
# added again with the agent's own `mcp` command: a changed entry takes
# effect, and servers added by hand under other names are never touched.
# Claude is registered once per config dir. An agent that is not installed is
# skipped.
# Sourced (not executed); the caller sources dybatpho with the `json` module
# first and owns strict mode.
# shellcheck shell=bash

#######################################
# @description Register every server into every installed agent
# @arg $1 string JSON object of servers: name to `{command, args, env}`
# @arg $@ string Claude config dirs to register into, after the first argument
# @exitcode 0 Every installed agent took every server
# @exitcode 1 At least one registration failed; the others still ran
#######################################
function agent_mcp::register {
  local servers
  dybatpho::expect_args servers -- "$@"
  shift
  local -a entries claude_dirs=("$@")
  # A document that does not parse yields no entries, like an empty map.
  mapfile -t entries < <(dybatpho::json_eval "${servers}" 'to_entries[]' 2> /dev/null || true)
  if ((${#entries[@]} == 0)); then
    dybatpho::warn "No MCP servers to register"
    return 1
  fi
  local entry name dir status=0
  local -a mcp_command mcp_env
  for entry in ${entries[@]+"${entries[@]}"}; do
    name="$(dybatpho::json_get "${entry}" '.key')"
    # ponytail: one value per line, so an argument holding a newline is split.
    mapfile -t mcp_command < <(dybatpho::json_get "${entry}" \
      'select(.value.command // "" | length > 0) | [.value.command] + (.value.args // []) | .[]')
    mapfile -t mcp_env < <(dybatpho::json_get "${entry}" '.value.env // {} | to_entries[] | "\(.key)=\(.value)"')
    if [[ -z "${mcp_command[0]-}" ]]; then
      dybatpho::warn "MCP server ${name} has no command, skipped"
      status=1
      continue
    fi
    if dybatpho::is command claude; then
      for dir in ${claude_dirs[@]+"${claude_dirs[@]}"}; do
        dybatpho::is dir "${dir}" || continue
        agent_mcp::claude "${dir}" "${name}" || status=1
      done
    fi
    if dybatpho::is command gemini; then
      agent_mcp::gemini "${name}" || status=1
    fi
    if dybatpho::is command codex; then
      agent_mcp::codex "${name}" || status=1
    fi
  done
  return "${status}"
}

#######################################
# @description Register one server into Claude, user scope of one config dir
# @arg $1 string Claude config dir
# @arg $2 string Server name
# @env mcp_command array Command and its arguments
# @env mcp_env array KEY=VALUE pairs
#######################################
function agent_mcp::claude {
  local dir name
  dybatpho::expect_args dir name -- "$@"
  local -a flags=()
  local pair
  for pair in ${mcp_env[@]+"${mcp_env[@]}"}; do flags+=(-e "${pair}"); done
  # The home Claude runs with CLAUDE_CONFIG_DIR unset and keeps its user
  # scope in ~/.claude.json; set to ~/.claude, it would write
  # ~/.claude/.claude.json, which that Claude never reads. Unset it rather
  # than leave it: apply may run from a shell that exports another context's.
  local -a run=(env CLAUDE_CONFIG_DIR="${dir}")
  [[ "${dir%/}" != "${HOME}/.claude" ]] || run=(env -u CLAUDE_CONFIG_DIR)
  # `add` refuses a name that exists, and `remove` fails on one that does not.
  "${run[@]}" claude mcp remove "${name}" -s user &> /dev/null || true
  # The name goes before -e, whose variadic value would swallow it.
  if ! "${run[@]}" claude mcp add -s user "${name}" ${flags[@]+"${flags[@]}"} \
    -- "${mcp_command[@]}" > /dev/null; then
    dybatpho::warn "Claude (${dir}) did not take MCP server ${name}"
    return 1
  fi
  dybatpho::info "Registered MCP server ${name} in Claude (${dir})"
}

#######################################
# @description Register one server into Gemini, user scope
# @arg $1 string Server name
# @env mcp_command array Command and its arguments
# @env mcp_env array KEY=VALUE pairs
#######################################
function agent_mcp::gemini {
  local name
  dybatpho::expect_args name -- "$@"
  local -a flags=()
  local pair
  for pair in ${mcp_env[@]+"${mcp_env[@]}"}; do flags+=(-e "${pair}"); done
  gemini mcp remove -s user "${name}" &> /dev/null || true
  if ! gemini mcp add -s user ${flags[@]+"${flags[@]}"} "${name}" "${mcp_command[@]}" > /dev/null; then
    dybatpho::warn "Gemini did not take MCP server ${name}"
    return 1
  fi
  dybatpho::info "Registered MCP server ${name} in Gemini"
}

#######################################
# @description Register one server into Codex
# @arg $1 string Server name
# @env mcp_command array Command and its arguments
# @env mcp_env array KEY=VALUE pairs
#######################################
function agent_mcp::codex {
  local name
  dybatpho::expect_args name -- "$@"
  local -a flags=()
  local pair
  for pair in ${mcp_env[@]+"${mcp_env[@]}"}; do flags+=(--env "${pair}"); done
  # `add` merges into an existing entry, so a dropped env key would survive.
  codex mcp remove "${name}" &> /dev/null || true
  if ! codex mcp add "${name}" ${flags[@]+"${flags[@]}"} -- "${mcp_command[@]}" > /dev/null; then
    dybatpho::warn "Codex did not take MCP server ${name}"
    return 1
  fi
  dybatpho::info "Registered MCP server ${name} in Codex"
}
