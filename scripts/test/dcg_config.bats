#!/usr/bin/env bats
# @file dcg_config.bats
# @brief Tests for home/dot_config/dcg/config.toml
# @description
#   Feeds commands to dcg as a PreToolUse payload, in a throwaway home, and
#   checks its verdict; no command is executed. `dcg test` is no substitute:
#   it ignores the hook's time budget and reports a prompt as a denial.

setup() {
  command -v dcg > /dev/null || skip "dcg is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  export HOME="${BATS_TEST_TMPDIR}" XDG_CONFIG_HOME="${BATS_TEST_TMPDIR}/.config"
  unset DCG_CONFIG DCG_HOOK_TIMEOUT_MS
  mkdir -p "${XDG_CONFIG_HOME}/dcg"
  # Linked, not copied: chezmoi runs in `mode: symlink`.
  ln -s "${root}/home/dot_config/dcg/config.toml" "${XDG_CONFIG_HOME}/dcg/config.toml"
}

# @description Print dcg's hook decision on a command
# @arg $1 string Command to judge
# @stdout `deny`, `ask`, or nothing when dcg lets the command through
verdict() {
  jq -n --arg c "$1" \
    '{hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: $c}}' \
    | dcg 2> /dev/null | jq -r '.hookSpecificOutput.permissionDecision'
}

@test "a rule of the last packs is denied within the time budget" {
  [ "$(verdict 'terraform destroy')" = "deny" ]
  [ "$(verdict 'git add .')" = "deny" ]
}

@test "a plain rebase passes" {
  [ -z "$(verdict 'git rebase main')" ]
  [ -z "$(verdict 'git rebase --onto main old topic')" ]
  [ -z "$(verdict 'git rebase --abort')" ]
}

@test "a rebase does not carry another command past dcg" {
  [ "$(verdict 'git rebase main && git push --mirror')" = "deny" ]
  [ "$(verdict $'git rebase main\ngit push origin main')" = "deny" ]
  [ "$(verdict 'git rebase -x ./script main')" = "deny" ]
}

@test "other history rewrites stay denied" {
  [ "$(verdict 'git commit --amend')" = "deny" ]
}

@test "a harmless command passes" {
  [ -z "$(verdict 'git status')" ]
}
