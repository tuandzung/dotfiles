#!/usr/bin/env bats
# @file antigravity_config.bats
# @brief Tests for the Antigravity settings and hooks in home/private_dot_gemini/
# @description
#   Renders modify_private_settings.json over a sample live file, and runs the
#   hooks as black boxes through the command line hooks.json gives them.
#   Rendering goes through a scratch source tree linked to this checkout: the
#   Claude settings glob .git/modules, which fails in a worktree, where .git
#   is a file.

bats_require_minimum_version 1.5.0

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  local root hook
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  TREE="$(realpath "${BATS_FILE_TMPDIR}")/tree"
  GEMINI="${root}/home/private_dot_gemini"
  export TREE GEMINI
  mkdir -p "${TREE}/.git/modules"
  cp "${root}/.chezmoiroot" "${TREE}/"
  ln -s "${root}/home" "${TREE}/home"
  ln -s "${root}/scripts" "${TREE}/scripts"

  export LIVE='{"colorScheme":"dark","historySize":5000,"futureKey":{"x":1},
    "agentMode":"plan","trustedWorkspaces":["/w/a"],
    "permissions":{"allow":["command(ls)"],"deny":["command(foo)","read_file('"${TREE}"'/gone/secrets)"]}}'
  render_settings <<< "${LIVE}" > "${BATS_FILE_TMPDIR}/settings.json"
  render "${root}/home/private_dot_claude/settings.json.tmpl" > "${BATS_FILE_TMPDIR}/claude.json"
  render "${GEMINI}/config/hooks.json.tmpl" > "${BATS_FILE_TMPDIR}/hooks.json"
  mkdir -p "${BATS_FILE_TMPDIR}/hooks"
  for hook in guard lint-shell; do
    render "${GEMINI}/config/hooks/executable_${hook}.sh.tmpl" > "${BATS_FILE_TMPDIR}/hooks/${hook}.sh"
  done
}

setup() {
  SETTINGS="${BATS_FILE_TMPDIR}/settings.json"
  CLAUDE="${BATS_FILE_TMPDIR}/claude.json"
  HOOKS="${BATS_FILE_TMPDIR}/hooks.json"
  TMP="$(realpath "${BATS_TEST_TMPDIR}")"
}

render() {
  chezmoi execute-template --source "${TREE}" --file "$1"
}

render_settings() {
  chezmoi execute-template --source "${TREE}" --with-stdin \
    --file "${GEMINI}/antigravity-cli/modify_private_settings.json"
}

# Run a hook with the command hooks.json registers, from the rendered copies.
run_hook() {
  local command
  export INPUT="$2"
  command="$(jq -r --arg hook "$1" '.[$hook] | (.PreToolUse // .PostToolUse)[0].hooks[0].command' "${HOOKS}")"
  command="${command//"${HOME}/.gemini/config/hooks"/"${HOOK_DIR:-${BATS_FILE_TMPDIR}/hooks}"}"
  # shellcheck disable=SC2016 # expanded by the inner shell, not here
  run --separate-stderr sh -c 'printf "%s" "${INPUT}" | { '"${command}"'; }'
}

command_call() {
  jq -nc --arg c "$1" '{toolCall: {name: "run_command", args: {CommandLine: $c}},
    hookEventName: "PreToolUse", cwd: "/tmp"}'
}

file_call() {
  jq -nc --arg t "$1" --arg p "$2" --arg d "${3-/tmp}" '{toolCall: {name: $t, args: {Path: $p}}, cwd: $d}'
}

assert_decision() {
  [ "${status}" -eq 0 ]
  # One JSON object and nothing else: Antigravity ignores a hook that prints more.
  [ "$(jq -s 'length' <<< "${output}")" -eq 1 ]
  [ "$(jq -r '.decision // "none"' <<< "${output}")" = "$1" ]
}

@test "settings: live keys survive and managed keys win" {
  run jq -e '.colorScheme == "dark" and .historySize == 5000 and .futureKey.x == 1
    and .trustedWorkspaces == ["/w/a"] and .agentMode == "accept-edits"
    and .enableTerminalSandbox and .toolPermission == "proceed-in-sandbox"
    and (.permissions.allow | index("command(ls)")) != null
    and (.permissions.deny | index("command(foo)")) != null' "${SETTINGS}"
  [ "${status}" -eq 0 ]
}

@test "settings: a stale deny rule of this checkout is dropped" {
  run jq -e '.permissions.deny | map(select(contains("/gone/"))) == []' "${SETTINGS}"
  [ "${status}" -eq 0 ]
}

@test "settings: applying twice changes nothing" {
  render_settings < "${SETTINGS}" > "${TMP}/again.json"
  cmp "${SETTINGS}" "${TMP}/again.json"
}

@test "settings: a missing live file renders, a broken one fails" {
  render_settings < /dev/null | jq -e '.agentMode == "accept-edits"'
  run render_settings <<< '{"colorScheme":'
  [ "${status}" -ne 0 ]
}

@test "settings: every rule has a form Antigravity parses" {
  run jq -r '.permissions | (.allow + .ask + .deny)[]
    | select(test("^(command|read_file|write_file|read_url|execute_url|mcp)\\(.+\\)$") | not)' "${SETTINGS}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  # File rules take no glob and no tilde, literal commands no star.
  run jq -r '.permissions | (.allow + .ask + .deny)[]
    | select((test("^(read|write)_file") and (test("^[a-z_]+\\(/") | not))
      or (test("regex:") | not) and test("[*~]"))' "${SETTINGS}"
  [ -z "${output}" ]
}

@test "settings: every Claude command rule has a counterpart" {
  local kind
  for kind in allow ask deny; do
    run jq -rn --arg kind "${kind}" --slurpfile c "${CLAUDE}" --slurpfile s "${SETTINGS}" '
      $c[0].permissions[$kind][] | select(startswith("Bash("))
      | "command(" + (.[5:-1] | sub(":\\*$"; "") | sub(" \\*$"; "") | sub("\\*$"; "")) + ")"
      | select(. as $r | $s[0].permissions[$kind] | index($r) == null)'
    [ "${status}" -eq 0 ]
    [ -z "${output}" ]
  done
  jq -e '.permissions.ask | index("command(git push)") != null' "${SETTINGS}"
  jq -e '.permissions.ask | index("command(regex:chezmoi -.*)") != null' "${SETTINGS}"
  jq -e --arg p "read_file(${HOME}/.ssh)" '.permissions.deny | index($p) != null' "${SETTINGS}"
}

@test "guard: a command dcg blocks is denied, a plain one is not" {
  command -v dcg > /dev/null || skip "dcg is not installed"
  run_hook guard "$(command_call 'git reset --hard HEAD~1')"
  assert_decision deny
  [[ "$(jq -r .reason <<< "${output}")" == *"BLOCKED by dcg"* ]]
  run_hook guard "$(command_call 'git status')"
  assert_decision none
}

@test "guard: a dcg that crashes or prints garbage denies" {
  command -v dcg > /dev/null || skip "dcg is not installed"
  local body
  mkdir -p "${TMP}/bin"
  for body in 'exit 3' 'echo oops'; do
    printf '#!/bin/sh\n%s\n' "${body}" > "${TMP}/bin/dcg"
    chmod +x "${TMP}/bin/dcg"
    PATH="${TMP}/bin:${PATH}" run_hook guard "$(command_call 'git status')"
    assert_decision deny
  done
}

@test "guard: secret paths are denied to every file tool" {
  local path tool
  # shellcheck disable=SC2088 # the hook expands the literal tilde itself
  for path in /x/a.age /x/.env /x/.env.prod /x/.envrc /x/secrets/data/y /x/secrets/data \
    file:///x/%2Eenvrc /x/y/../.envrc "${HOME}/.ssh/fake" "~/.ssh/fake" "${HOME}/.config/chezmoi/fake.key"; do
    for tool in read_file write_file edit_file; do
      run_hook guard "$(file_call "${tool}" "${path}")"
      assert_decision deny
    done
  done
}

@test "guard: a relative path and a symlink are resolved first" {
  mkdir -p "${TMP}/secrets/data"
  ln -s "${TMP}/secrets/data" "${TMP}/innocent"
  run_hook guard "$(file_call read_file "innocent/k" "${TMP}")"
  assert_decision deny
  run_hook guard "$(file_call read_file "k" "${TMP}/secrets/data")"
  assert_decision deny
}

@test "guard: an ordinary file and another tool pass" {
  run_hook guard "$(file_call edit_file "src/environment.ts" "${TMP}")"
  assert_decision none
  run_hook guard "$(file_call search_web "/x/.env")"
  assert_decision none
}

@test "guard: input it cannot read is denied" {
  local input
  for input in "" "not json" "{}" '{"toolCall":{"name":"read_file","args":{}}}'; do
    run_hook guard "${input}"
    assert_decision deny
  done
}

@test "guard: a missing script denies" {
  HOOK_DIR="${TMP}/nowhere" run_hook guard "$(command_call 'git status')"
  assert_decision deny
}

@test "lint-shell: findings replace the result, a clean file leaves it" {
  export HOME="${TMP}/home"
  mkdir -p "${HOME}/.claude/hooks"
  # A stand-in for Claude's hook: exit 2 with a finding for bad.sh only.
  cat > "${HOME}/.claude/hooks/lint-shell.sh" << 'EOF'
case "$(jq -r .tool_input.file_path)" in
  /w/bad.sh) echo "finding in bad.sh" >&2; exit 2 ;;
  /w/busy.sh) echo '{"hookSpecificOutput":{"additionalContext":"lint skipped"}}' ;;
esac
EOF
  # hooks.json was rendered with the real home, so call the script itself.
  lint() {
    export INPUT="$1"
    # shellcheck disable=SC2016 # expanded by the inner shell, not here
    run --separate-stderr bash -c 'bash "$0" <<< "${INPUT}"' "${BATS_FILE_TMPDIR}/hooks/lint-shell.sh"
    [ "${status}" -eq 0 ]
  }
  lint "$(file_call edit_file bad.sh /w)"
  [ "$(jq -r .overwriteResult <<< "${output}")" = "The edit was applied. finding in bad.sh" ]
  lint "$(file_call write_file /w/busy.sh)"
  [ "$(jq -r .overwriteResult <<< "${output}")" = "The edit was applied. lint skipped" ]
  lint "$(file_call write_file /w/good.sh)"
  [ "${output}" = "{}" ]
  lint "$(file_call edit_file /w/bad.sh | jq -c '.error = "no match"')"
  [ "${output}" = "{}" ]
}

@test "statusline: Claude's script accepts the Antigravity payload" {
  render "${TREE}/home/private_dot_claude/statusline.sh.tmpl" > "${TMP}/statusline.sh"
  run bash "${TMP}/statusline.sh" <<< '{"cwd":"/home/u/proj",
    "model":{"display_name":"Gemini (Medium)","effort":"medium"},
    "context_window":{"total_input_tokens":88244,"context_window_size":1048576,"used_percentage":14.24},"quota":{}}'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Gemini (Medium)"*"88k/1048k (14% used)"*"u/proj"* ]]
  # No model is selected yet when a session starts.
  run bash "${TMP}/statusline.sh" <<< '{"cwd":"/home/u/proj","model":null}'
  [ "${status}" -eq 0 ]
}
