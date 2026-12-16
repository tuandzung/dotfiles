#!/usr/bin/env bats
# @file claude_hooks.bats
# @brief Tests for the Claude hooks in home/private_dot_claude/hooks/
# @description
#   Renders each hook template once, then runs it as a black box: hook JSON on
#   stdin, and the exit code, stdout, stderr and files it leaves are what is
#   asserted. The same hooks sit byte for byte in the TCV config dir, so only
#   the private_dot_claude copy is rendered.

bats_require_minimum_version 1.5.0

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  local root name
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  for name in log-tool verify-on-stop worktree-create worktree-remove lint-shell route-agent; do
    chezmoi execute-template --source "${root}" \
      --file "${root}/home/private_dot_claude/hooks/executable_${name}.sh.tmpl" \
      > "${BATS_FILE_TMPDIR}/${name}.sh"
    chmod +x "${BATS_FILE_TMPDIR}/${name}.sh"
  done
}

setup() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  TMP="$(realpath "${BATS_TEST_TMPDIR}")"
  export XDG_STATE_HOME="${TMP}/state"
}

# bats `run` cannot take env assignments inline, so export the input first.
run_hook() {
  local name="$1"
  export INPUT="$2"
  shift 2
  # shellcheck disable=SC2016 # expanded by the inner bash, not here
  run --separate-stderr bash -c '"$0" "$@" <<< "${INPUT}"' "${BATS_FILE_TMPDIR}/${name}.sh" "$@"
}

# A line dyshellint flags (SC2086), kept in a variable so the single quotes are deliberate.
# shellcheck disable=SC2016 # the text is the script under test, not an expansion
UNQUOTED='echo $1'
# shellcheck disable=SC2016
UNQUOTED2='echo $2'

# A script with a header and strict mode, so the only findings are the lines
# passed in.
script() {
  printf '#!/usr/bin/env bash\n# @file x\n# @brief x\n# @description x\nset -euo pipefail\n'
  printf '%s\n' "$@"
}

new_repo() {
  REPO="${TMP}/repo"
  git init -q "${REPO}"
  git -C "${REPO}" commit -q --allow-empty -m init
}

# ---------------------------------------------------------------- log-tool

@test "log-tool skill: records the skill name as one JSON line" {
  run_hook log-tool '{"tool_input":{"skill":"tdd"},"cwd":"/w","session_id":"s1"}' skill
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  log="${XDG_STATE_HOME}/claude/skill-usage.jsonl"
  [ "$(wc -l < "${log}")" -eq 1 ]
  [ "$(jq -r '[.skill, .cwd, .session] | join(",")' "${log}")" = "tdd,/w,s1" ]
}

@test "log-tool skill: appends rather than overwrites" {
  run_hook log-tool '{"tool_input":{"skill":"a"}}' skill
  run_hook log-tool '{"tool_input":{"skill":"b"}}' skill
  [ "$(jq -r .skill "${XDG_STATE_HOME}/claude/skill-usage.jsonl" | paste -sd, -)" = "a,b" ]
}

@test "log-tool skill: a call without a skill name writes nothing" {
  run_hook log-tool '{"tool_input":{}}' skill
  [ "${status}" -eq 0 ]
  [ ! -e "${XDG_STATE_HOME}/claude/skill-usage.jsonl" ]
}

@test "log-tool agent: logs the named type and model" {
  run_hook log-tool '{"tool_input":{"subagent_type":"Explore","model":"haiku","description":"d"}}' agent
  [ "${status}" -eq 0 ]
  [ "$(jq -r '[.agent, .model, .description] | join(",")' \
    "${XDG_STATE_HOME}/claude/agent-usage.jsonl")" = "Explore,haiku,d" ]
}

@test "log-tool agent: no type is general-purpose and no model is inherit" {
  run_hook log-tool '{"tool_input":{"description":"d"}}' agent
  [ "$(jq -r '[.agent, .model] | join(",")' \
    "${XDG_STATE_HOME}/claude/agent-usage.jsonl")" = "general-purpose,inherit" ]
}

@test "log-tool agent: neither a type nor a description writes nothing" {
  run_hook log-tool '{"tool_input":{"model":"opus"}}' agent
  [ "${status}" -eq 0 ]
  [ ! -e "${XDG_STATE_HOME}/claude/agent-usage.jsonl" ]
}

@test "log-tool: an unknown kind or no kind exits 0 and writes nothing" {
  run_hook log-tool '{"tool_input":{"skill":"x"}}' bogus
  [ "${status}" -eq 0 ]
  run_hook log-tool '{"tool_input":{"skill":"x"}}'
  [ "${status}" -eq 0 ]
  [ ! -d "${XDG_STATE_HOME}/claude" ]
}

@test "log-tool: input that is not JSON still exits 0 and writes nothing" {
  run_hook log-tool 'not json' skill
  [ "${status}" -eq 0 ]
  [ ! -e "${XDG_STATE_HOME}/claude/skill-usage.jsonl" ]
}

@test "log-tool: an unwritable state dir does not fail the hook" {
  mkdir -p "${TMP}/ro"
  chmod 500 "${TMP}/ro"
  XDG_STATE_HOME="${TMP}/ro/state" run_hook log-tool '{"tool_input":{"skill":"x"}}' skill
  chmod 700 "${TMP}/ro"
  [ "${status}" -eq 0 ]
}

# ---------------------------------------------------------- verify-on-stop

# Write a transcript to ${TMP}/t.jsonl from lines such as `user`, `edit PATH`
# and `bash COMMAND`, in order.
transcript() {
  : > "${TMP}/t.jsonl"
  local line kind arg
  for line in "$@"; do
    kind="${line%% *}"
    arg="${line#* }"
    case "${kind}" in
      user) jq -cn --arg t "${arg}" '{type: "user", message: {content: $t}}' ;;
      result) jq -cn '{type: "user", message: {content: [{type: "tool_result", content: "ok"}]}}' ;;
      edit) jq -cn --arg p "${arg}" '{type: "assistant", message: {content: [
        {type: "tool_use", name: "Edit", input: {file_path: $p}}]}}' ;;
      bash) jq -cn --arg c "${arg}" '{type: "assistant", message: {content: [
        {type: "tool_use", name: "Bash", input: {command: $c}}]}}' ;;
    esac >> "${TMP}/t.jsonl"
  done
}

stop() {
  run_hook verify-on-stop "$(jq -cn --arg p "${TMP}/t.jsonl" --argjson a "${1:-false}" \
    '{transcript_path: $p, stop_hook_active: $a}')"
}

@test "verify-on-stop: blocks when code was edited and nothing checked it" {
  transcript "user fix it" "edit /r/a.sh"
  stop
  [ "${status}" -eq 0 ]
  [ "$(jq -r .decision <<< "${output}")" = "block" ]
  [[ "$(jq -r .reason <<< "${output}")" == *"/r/a.sh"* ]]
}

@test "verify-on-stop: passes when a test ran after the edit" {
  transcript "user fix it" "edit /r/a.sh" "bash scripts/test.sh --changed"
  stop
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "verify-on-stop: blocks when the only check ran before the edit" {
  transcript "user fix it" "bash bats x.bats" "edit /r/a.sh"
  stop
  [ "$(jq -r .decision <<< "${output}")" = "block" ]
}

@test "verify-on-stop: a command that is not a check does not count" {
  transcript "user fix it" "edit /r/a.sh" "bash git status"
  stop
  [ "$(jq -r .decision <<< "${output}")" = "block" ]
}

@test "verify-on-stop: a tool name inside a longer word does not count" {
  transcript "user fix it" "edit /r/a.sh" "bash echo pytester"
  stop
  [ "$(jq -r .decision <<< "${output}")" = "block" ]
}

@test "verify-on-stop: prose-only edits pass" {
  transcript "user doc it" "edit /r/README.md" "edit /r/notes.txt"
  stop
  [ -z "${output}" ]
}

@test "verify-on-stop: an edit from an earlier turn is not held against this one" {
  transcript "user first" "edit /r/a.sh" "user second" "bash echo hi"
  stop
  [ -z "${output}" ]
}

@test "verify-on-stop: tool results do not start a new turn" {
  transcript "user fix it" "edit /r/a.sh" "result"
  stop
  [ "$(jq -r .decision <<< "${output}")" = "block" ]
}

@test "verify-on-stop: stop_hook_active always passes" {
  transcript "user fix it" "edit /r/a.sh"
  stop true
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "verify-on-stop: a missing or unreadable transcript passes" {
  run_hook verify-on-stop '{"transcript_path":"/nonexistent/t.jsonl"}'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  run_hook verify-on-stop '{}'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "verify-on-stop: input that is not JSON passes" {
  run_hook verify-on-stop 'not json'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

# --------------------------------------------------------- worktree-create

@test "worktree-create: makes <repo>/.worktrees/<name> on a worktree-<name> branch" {
  new_repo
  run_hook worktree-create "$(jq -cn --arg c "${REPO}" '{name: "feat", cwd: $c}')"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${REPO}/.worktrees/feat" ]
  [ -d "${REPO}/.worktrees/feat" ]
  [ "$(git -C "${REPO}/.worktrees/feat" branch --show-current)" = "worktree-feat" ]
}

@test "worktree-create: a nested name makes nested directories" {
  new_repo
  run_hook worktree-create "$(jq -cn --arg c "${REPO}" '{name: "a/b", cwd: $c}')"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${REPO}/.worktrees/a/b" ]
}

@test "worktree-create: reusing a name returns the same worktree" {
  new_repo
  in="$(jq -cn --arg c "${REPO}" '{name: "feat", cwd: $c}')"
  run_hook worktree-create "${in}"
  run_hook worktree-create "${in}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${REPO}/.worktrees/feat" ]
}

@test "worktree-create: an existing branch is checked out again" {
  new_repo
  git -C "${REPO}" branch worktree-feat
  run_hook worktree-create "$(jq -cn --arg c "${REPO}" '{name: "feat", cwd: $c}')"
  [ "${status}" -eq 0 ]
  [ "$(git -C "${REPO}/.worktrees/feat" branch --show-current)" = "worktree-feat" ]
}

@test "worktree-create: run from inside a worktree it still uses the main checkout" {
  new_repo
  run_hook worktree-create "$(jq -cn --arg c "${REPO}" '{name: "one", cwd: $c}')"
  run_hook worktree-create "$(jq -cn --arg c "${REPO}/.worktrees/one" '{name: "two", cwd: $c}')"
  [ "${output}" = "${REPO}/.worktrees/two" ]
}

@test "worktree-create: refuses names that could escape .worktrees" {
  new_repo
  for name in .. ../x a/../b ./x a/./b "a b" "/abs" 'a;b'; do
    run_hook worktree-create "$(jq -cn --arg c "${REPO}" --arg n "${name}" '{name: $n, cwd: $c}')"
    [ "${status}" -ne 0 ] || {
      echo "accepted: ${name}"
      return 1
    }
  done
  [ ! -e "${REPO}/.worktrees" ]
}

@test "worktree-create: a missing name fails" {
  new_repo
  run_hook worktree-create "$(jq -cn --arg c "${REPO}" '{cwd: $c}')"
  [ "${status}" -ne 0 ]
}

# --------------------------------------------------------- worktree-remove

@test "worktree-remove: removes a worktree the create hook made" {
  new_repo
  run_hook worktree-create "$(jq -cn --arg c "${REPO}" '{name: "feat", cwd: $c}')"
  run_hook worktree-remove "$(jq -cn --arg p "${REPO}/.worktrees/feat" '{worktree_path: $p}')"
  [ "${status}" -eq 0 ]
  [ ! -e "${REPO}/.worktrees/feat" ]
  [[ "$(git -C "${REPO}" worktree list)" != *feat* ]]
}

@test "worktree-remove: keeps the main checkout and any directory outside .worktrees" {
  new_repo
  mkdir -p "${TMP}/other"
  for p in "${REPO}" "${TMP}/other" "${REPO}/.worktrees"; do
    mkdir -p "${REPO}/.worktrees"
    run_hook worktree-remove "$(jq -cn --arg p "${p}" '{worktree_path: $p}')"
    [ "${status}" -eq 0 ]
    [ -d "${p}" ] || {
      echo "removed: ${p}"
      return 1
    }
  done
  [ -d "${REPO}/.git" ]
}

@test "worktree-remove: refuses a path that goes through a symlink" {
  mkdir -p "${TMP}/real/.worktrees/x" "${TMP}/via"
  ln -s "${TMP}/real/.worktrees" "${TMP}/via/.worktrees"
  run_hook worktree-remove "$(jq -cn --arg p "${TMP}/via/.worktrees/x" '{worktree_path: $p}')"
  [ "${status}" -eq 0 ]
  [ -d "${TMP}/real/.worktrees/x" ]
}

@test "worktree-remove: a plain directory under .worktrees is deleted without git" {
  mkdir -p "${TMP}/nogit/.worktrees/x"
  run_hook worktree-remove "$(jq -cn --arg p "${TMP}/nogit/.worktrees/x" '{worktree_path: $p}')"
  [ "${status}" -eq 0 ]
  [ ! -e "${TMP}/nogit/.worktrees/x" ]
}

@test "worktree-remove: a missing, null or absent path exits 0" {
  run_hook worktree-remove '{"worktree_path":"/nonexistent/.worktrees/x"}'
  [ "${status}" -eq 0 ]
  run_hook worktree-remove '{"worktree_path":null}'
  [ "${status}" -eq 0 ]
  run_hook worktree-remove '{}'
  [ "${status}" -eq 0 ]
}

# -------------------------------------------------------------- lint-shell

lint() {
  run_hook lint-shell "$(jq -cn --arg f "$1" '{tool_input: {file_path: $f}}')"
}

need_lint() {
  command -v dyshellint > /dev/null || skip "dyshellint is not installed"
}

@test "lint-shell: files that are not shell scripts pass silently" {
  need_lint
  printf '%s\n' "${UNQUOTED}" > "${TMP}/a.txt"
  printf '#!/usr/bin/env python3\nprint(1)\n' > "${TMP}/tool"
  printf '#!/usr/bin/env bash\n%s\n' "${UNQUOTED}" > "${TMP}/a.sh.tmpl"
  for f in "${TMP}/a.txt" "${TMP}/tool" "${TMP}/a.sh.tmpl" "${TMP}/missing.sh"; do
    lint "${f}"
    [ "${status}" -eq 0 ] || {
      echo "failed: ${f}"
      return 1
    }
    [ -z "${output}" ]
  done
}

@test "lint-shell: input with no file path passes" {
  need_lint
  run_hook lint-shell '{"tool_input":{}}'
  [ "${status}" -eq 0 ]
}

@test "lint-shell: a finding in a file git does not track exits 2 with the report" {
  need_lint
  printf '#!/usr/bin/env bash\n%s\n' "${UNQUOTED}" > "${TMP}/bad.sh"
  chmod +x "${TMP}/bad.sh"
  lint "${TMP}/bad.sh"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"dyshellint reported new findings in ${TMP}/bad.sh"* ]]
}

@test "lint-shell: an extensionless script is recognized by its shebang" {
  need_lint
  printf '#!/usr/bin/env bash\n%s\n' "${UNQUOTED}" > "${TMP}/tool"
  chmod +x "${TMP}/tool"
  lint "${TMP}/tool"
  [ "${status}" -eq 2 ]
}

@test "lint-shell: a finding the committed version already had passes" {
  need_lint
  new_repo
  script "${UNQUOTED}" > "${REPO}/old.sh"
  chmod +x "${REPO}/old.sh"
  git -C "${REPO}" add old.sh
  git -C "${REPO}" commit -q -m old
  script "# touched" "${UNQUOTED}" > "${REPO}/old.sh"
  lint "${REPO}/old.sh"
  [ "${status}" -eq 0 ]
}

@test "lint-shell: only the findings added since HEAD are reported" {
  need_lint
  new_repo
  script "${UNQUOTED}" > "${REPO}/old.sh"
  chmod +x "${REPO}/old.sh"
  git -C "${REPO}" add old.sh
  git -C "${REPO}" commit -q -m old
  script "${UNQUOTED}" "${UNQUOTED2}" > "${REPO}/old.sh"
  lint "${REPO}/old.sh"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"old.sh:7:"* ]]
  [[ "${stderr}" != *"old.sh:6:"* ]]
}

@test "lint-shell: an old finding the edit only reworded is not new" {
  need_lint
  new_repo
  # No header at all reads "no file header"; a comment without the tags
  # reads "file header is missing ...": the same BSG020, worded differently.
  printf '#!/usr/bin/env bash\nset -euo pipefail\n:\n' > "${REPO}/old.sh"
  chmod +x "${REPO}/old.sh"
  git -C "${REPO}" add old.sh
  git -C "${REPO}" commit -q -m old
  printf '#!/usr/bin/env bash\n# touched\nset -euo pipefail\n:\n' > "${REPO}/old.sh"
  lint "${REPO}/old.sh"
  [ "${status}" -eq 0 ]
}

@test "lint-shell: one more finding of an old rule is still new" {
  need_lint
  new_repo
  script "a=1" > "${REPO}/old.sh"
  chmod +x "${REPO}/old.sh"
  git -C "${REPO}" add old.sh
  git -C "${REPO}" commit -q -m old
  script "a=1" "b=2" > "${REPO}/old.sh"
  lint "${REPO}/old.sh"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"old.sh:7:"*"[SC2034] b appears unused"* ]]
  [[ "${stderr}" != *"old.sh:6:"* ]]
}

@test "lint-shell: executable_ sources are not held to the executable bit" {
  need_lint
  printf '#!/usr/bin/env bash\n: \n' > "${TMP}/executable_tool.sh"
  lint "${TMP}/executable_tool.sh"
  [[ "${stderr}" != *BSG037* ]]
}

# ------------------------------------------------------------- route-agent

# The project and config dirs the gate looks in for agent definitions, kept
# inside the test so the machine's own agents never decide a case.
route_env() {
  export CLAUDE_PROJECT_DIR="${TMP}/project" CLAUDE_CONFIG_DIR="${TMP}/config"
  mkdir -p "${CLAUDE_PROJECT_DIR}/.claude/agents" "${CLAUDE_CONFIG_DIR}/agents"
  unset CLAUDE_AGENT_ROUTING
}

# A spawn of a subagent type with no model, in session s1.
spawn() {
  printf '{"session_id":"s1","tool_input":{"subagent_type":"%s","description":"d","prompt":"p"}}' "$1"
}

decision() {
  jq -r '.hookSpecificOutput.permissionDecision // "none"' <<< "$1"
}

@test "route-agent: a spawn with no model is denied with how to route it" {
  route_env
  run_hook route-agent "$(spawn general-purpose)" gate
  [ "${status}" -eq 0 ]
  [ "$(decision "${output}")" = deny ]
  reason="$(jq -r .hookSpecificOutput.permissionDecisionReason <<< "${output}")"
  [[ "${reason}" == *"haiku for search"* && "${reason}" == *"opus for review"* ]]
  [[ "${reason}" == *'laya_preset with preset "router"'* && "${reason}" == *"0-1 haiku, 2 sonnet, 3 opus"* ]]
}

@test "route-agent: a spawn naming a model, or a fork, passes untouched" {
  route_env
  run_hook route-agent '{"session_id":"s1","tool_input":{"subagent_type":"code-reviewer","model":"sonnet"}}' gate
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  run_hook route-agent '{"session_id":"s1","tool_input":{"subagent_type":"fork","prompt":"p"}}' gate
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "route-agent: an agent_tiers type gets its tier's model, every other field kept" {
  route_env
  run_hook route-agent "$(spawn code-reviewer)" gate
  [ "${status}" -eq 0 ]
  [ "$(decision "${output}")" = allow ]
  [ "$(jq -c .hookSpecificOutput.updatedInput <<< "${output}")" \
    = '{"subagent_type":"code-reviewer","description":"d","prompt":"p","model":"opus"}' ]
}

@test "route-agent: agent_tiers wins over the model a definition pins" {
  route_env
  printf -- '---\nname: search-specialist\nmodel: sonnet\n---\n' \
    > "${CLAUDE_CONFIG_DIR}/agents/search-specialist.md"
  run_hook route-agent "$(spawn search-specialist)" gate
  [ "$(jq -r .hookSpecificOutput.updatedInput.model <<< "${output}")" = haiku ]
}

@test "route-agent: a definition pinning a model passes, one on inherit does not" {
  route_env
  printf -- '---\nname: pinned\nmodel: "sonnet"\n---\n' > "${CLAUDE_PROJECT_DIR}/.claude/agents/pinned.md"
  printf -- '---\nname: loose\nmodel: inherit\n---\n' > "${CLAUDE_CONFIG_DIR}/agents/loose.md"
  run_hook route-agent "$(spawn pinned)" gate
  [ -z "${output}" ]
  run_hook route-agent "$(spawn loose)" gate
  [ "$(decision "${output}")" = deny ]
}

@test "route-agent: a model line outside the frontmatter does not count" {
  route_env
  printf -- '---\nname: body\n---\nmodel: sonnet\n' > "${CLAUDE_CONFIG_DIR}/agents/body.md"
  run_hook route-agent "$(spawn body)" gate
  [ "$(decision "${output}")" = deny ]
}

@test "route-agent: a laya call recorded in this session opens the gate for 15 minutes" {
  route_env
  run_hook route-agent '{"session_id":"s1","tool_name":"mcp__laya__laya_preset"}' record
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  run_hook route-agent "$(spawn general-purpose)" gate
  [ -z "${output}" ]
}

@test "route-agent: an old record, or another session's, keeps the gate shut" {
  route_env
  mkdir -p "${XDG_STATE_HOME}/claude"
  printf '{"ts":%s,"session":"s1"}\n{"ts":%s,"session":"s2"}\n' "$(($(date +%s) - 901))" "$(date +%s)" \
    > "${XDG_STATE_HOME}/claude/agent-routes.jsonl"
  run_hook route-agent "$(spawn general-purpose)" gate
  [ "$(decision "${output}")" = deny ]
}

@test "route-agent: warn lets the spawn through with the advice as context" {
  route_env
  CLAUDE_AGENT_ROUTING=warn run_hook route-agent "$(spawn general-purpose)" gate
  [ "$(decision "${output}")" = none ]
  [[ "$(jq -r .hookSpecificOutput.additionalContext <<< "${output}")" == *laya_preset* ]]
}

@test "route-agent: off turns the gate off, tiers included" {
  route_env
  CLAUDE_AGENT_ROUTING=off run_hook route-agent "$(spawn code-reviewer)" gate
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "route-agent: input that is not JSON passes, and record writes nothing" {
  route_env
  run_hook route-agent 'not json' gate
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  run_hook route-agent '{"tool_name":"mcp__laya__laya_preset"}' record
  [ "${status}" -eq 0 ]
  [ ! -e "${XDG_STATE_HOME}/claude/agent-routes.jsonl" ]
}

@test "route-agent: a plugin's subagent passes on its own definition" {
  route_env
  run_hook route-agent "$(spawn superpowers:code-reviewer)" gate
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "route-agent: a torn ledger line, before or after the record, keeps the window open" {
  route_env
  mkdir -p "${XDG_STATE_HOME}/claude"
  printf '{"ts":1,"sess\n5\n{"ts":%s,"session":"s1"}\n{"ts":2,"se\n' "$(date +%s)" \
    > "${XDG_STATE_HOME}/claude/agent-routes.jsonl"
  run_hook route-agent "$(spawn general-purpose)" gate
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}
