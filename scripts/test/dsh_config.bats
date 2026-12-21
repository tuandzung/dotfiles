#!/usr/bin/env bats
# @file dsh_config.bats
# @brief Tests for home/private_dot_dsh/cordis.patch.yml.tmpl and hooks.json.tmpl
# @description
#   Renders the DeepSeek Harness home patch and the hooks file once. The patch
#   must hold one mcp-client row per server in the mcp: map of
#   ai/ai-data.yaml.tmpl, so a server dropped from it fails here.

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  command -v yq > /dev/null || skip "yq is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  PATCH="${BATS_FILE_TMPDIR}/cordis.patch.yml"
  HOOKS="${BATS_FILE_TMPDIR}/hooks.json"
  DATA="${BATS_FILE_TMPDIR}/ai-data.yaml"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/private_dot_dsh/cordis.patch.yml.tmpl" > "${PATCH}"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/private_dot_dsh/hooks.json.tmpl" > "${HOOKS}"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/.chezmoitemplates/ai/ai-data.yaml.tmpl" > "${DATA}"
  export PATCH HOOKS DATA
}

@test "cordis.patch.yml has one mcp-client row per ai-data MCP server" {
  local expected actual
  expected="$(yq -r '.mcp | keys | .[]' "${DATA}" | sort)"
  [ -n "${expected}" ]
  actual="$(yq -r '.[0].insert[]
    | select(.name == "@deepseek-ai/dsh-mcp-client") | .config.serverName' "${PATCH}" | sort)"
  [ "${actual}" = "${expected}" ]
}

@test "cordis.patch.yml inserts the hooks bridge pointing at hooks.json" {
  run yq -r '.[0].insert[] | select(.name == "@deepseek-ai/dsh-hooks-claude-code") | .config.configPath' "${PATCH}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == */.dsh/hooks.json ]]
}

@test "hooks.json is valid JSON with dcg on the bash tool" {
  run jq -r '.hooks.PreToolUse[] | select(.matcher == "bash") | .hooks[].command' "${HOOKS}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "dcg" ]
}
