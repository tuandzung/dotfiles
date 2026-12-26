#!/usr/bin/env bats
# @file omp_config.bats
# @brief Tests for oh-my-pi settings, MCP config, rules, and extensions in home/private_dot_omp/
# @description
#   Renders modify_config.yml over a sample live file, validates mcp.json and
#   RULES.md against ai/ai-data.yaml.tmpl and ai/all.md.tmpl, and exercises
#   extensions/guard.ts directly under bun against a mock ExtensionAPI harness.
#   Rendering goes through a scratch source tree linked to this checkout: the
#   Claude settings glob .git/modules, which fails in a worktree, where .git
#   is a file.

bats_require_minimum_version 1.5.0

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  command -v yq > /dev/null || skip "yq is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  TREE="$(realpath "${BATS_FILE_TMPDIR}")/tree"
  OMP="${root}/home/private_dot_omp/agent"
  export TREE OMP
  mkdir -p "${TREE}/.git/modules"
  cp "${root}/.chezmoiroot" "${TREE}/"
  ln -s "${root}/home" "${TREE}/home"
  ln -s "${root}/scripts" "${TREE}/scripts"

  LIVE="$(
    cat << 'EOF'
modelRoles:
  default: anthropic/claude-sonnet-4-5:high
theme:
  dark: titanium
customUserKey: keep-me
tools:
  approvalMode: yolo
task:
  enableLsp: false
  maxConcurrency: 3
EOF
  )"
  export LIVE

  chezmoi execute-template --source "${TREE}" --with-stdin \
    --file "${OMP}/modify_config.yml" <<< "${LIVE}" > "${BATS_FILE_TMPDIR}/config.yml"
  chezmoi execute-template --source "${TREE}" \
    --file "${OMP}/mcp.json.tmpl" > "${BATS_FILE_TMPDIR}/mcp.json"
  chezmoi execute-template --source "${TREE}" \
    --file "${OMP}/lsp.json.tmpl" > "${BATS_FILE_TMPDIR}/lsp.json"
  chezmoi execute-template --source "${TREE}" \
    --file "${OMP}/RULES.md.tmpl" > "${BATS_FILE_TMPDIR}/RULES.md"
  chezmoi execute-template --source "${TREE}" \
    --file "${root}/home/.chezmoitemplates/ai/ai-data.yaml.tmpl" > "${BATS_FILE_TMPDIR}/ai-data.yaml"
  mkdir -p "${BATS_FILE_TMPDIR}/extensions"
  local ext
  for ext in guard lint-shell notify sandbox; do
    chezmoi execute-template --source "${TREE}" \
      --file "${OMP}/extensions/${ext}.ts.tmpl" > "${BATS_FILE_TMPDIR}/extensions/${ext}.ts"
  done
}

setup() {
  CONFIG="${BATS_FILE_TMPDIR}/config.yml"
  MCP="${BATS_FILE_TMPDIR}/mcp.json"
  LSP="${BATS_FILE_TMPDIR}/lsp.json"
  RULES="${BATS_FILE_TMPDIR}/RULES.md"
  DATA="${BATS_FILE_TMPDIR}/ai-data.yaml"
  EXT_DIR="${BATS_FILE_TMPDIR}/extensions"
  TMP="$(realpath "${BATS_TEST_TMPDIR}")"
}

run_guard() {
  local event_json="$1"
  local has_ui="${2:-false}"
  local confirm_result="${3:-false}"
  bun -e '
    const { default: guard } = await import(process.argv[1]);
    const event = JSON.parse(process.argv[2]);
    const hasUI = process.argv[3] === "true";
    const confirmResult = process.argv[4] === "true";
    let handler;
    const pi = { on(name, fn) { if (name === "tool_call") handler = fn; } };
    guard(pi);
    let prompted = false;
    const ctx = {
      cwd: process.argv[5],
      hasUI,
      ui: { async confirm() { prompted = true; return confirmResult; } },
    };
    const res = await handler(event, ctx);
    console.log(JSON.stringify({ res: res ?? null, prompted }));
  ' "${EXT_DIR}/guard.ts" "${event_json}" "${has_ui}" "${confirm_result}" "${TMP}"
}

@test "RULES.md renders credentials, destructive-commands, and agent-parity including oh-my-pi" {
  grep -q "# Credentials and secrets" "${RULES}"
  grep -q "# Destructive commands" "${RULES}"
  grep -q "oh-my-pi" "${RULES}"
}

@test "modify_config.yml preserves user-owned keys while managing policy keys" {
  run yq -r '.customUserKey' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "keep-me" ]

  run yq -r '.modelRoles.default' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "anthropic/claude-sonnet-4-5:high" ]

  run yq -r '.tools.approvalMode' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "write" ]

  run yq -r '.bash.gitGuard' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "true" ]

  run yq -r '.skills.enableAgentsUser' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "true" ]
}

@test "modify_config.yml turns language servers on for subagents, keeping other task keys" {
  run yq -r '.task.enableLsp, .task.maxConcurrency' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'true\n3' ]
}

@test "modify_config.yml orders bash.patterns as deny, then prompt, then allow" {
  run yq -r '.bash.patterns[].approval' "${CONFIG}"
  [ "${status}" -eq 0 ]
  local stage=0 line
  for line in "${lines[@]}"; do
    case "${line}" in
      deny)
        [ "${stage}" -le 0 ]
        ;;
      prompt)
        [ "${stage}" -le 1 ]
        stage=1
        ;;
      allow)
        stage=2
        ;;
      *)
        echo "unexpected approval: ${line}"
        return 1
        ;;
    esac
  done
  [ "${stage}" -eq 2 ]
}

@test "modify_config.yml gates eval and allows laya MCP tools" {
  run yq -r '.tools.approval.eval' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "prompt" ]

  run yq -r '.tools.approval.mcp__laya_preset' "${CONFIG}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "allow" ]
}

@test "modify_config.yml populates tools.restrictedFolders with concrete secret directories" {
  run yq -r '.tools.restrictedFolders[]' "${CONFIG}"
  [ "${status}" -eq 0 ]
  grep -qx "${HOME}/.ssh" <<< "${output}"
  grep -qx "${HOME}/.gnupg" <<< "${output}"
  grep -qx "${HOME}/.aws" <<< "${output}"
  grep -qx "${HOME}/.kube" <<< "${output}"
}

@test "mcp.json has one stdio server per ai-data MCP server" {
  local expected actual
  expected="$(yq -r '.mcp | keys | .[]' "${DATA}" | sort)"
  [ -n "${expected}" ]
  actual="$(jq -r '.mcpServers | keys[]' "${MCP}" | sort)"
  [ "${actual}" = "${expected}" ]
}

# Print the names of the lsp.json servers a jq condition selects, on one line.
lsp_servers() {
  jq -r "[.servers | to_entries[] | select(.value | $1) | .key] | sort | join(\" \")" "${LSP}"
}

@test "lsp.json shares, runs directly and disables the intended servers" {
  [ "$(lsp_servers .disabled)" = "tailwindcss ty" ]
  [ "$(lsp_servers '(.command // "") | endswith("/.local/bin/lsp-share")')" = "bashls \
docker_compose_language_service dockerls fish_lsp gitlab_ci_ls helm-ls ltex \
lua-language-server marksman neocmake pyright regal ruff taplo terraformls \
texlab tilt_ls tinymist vacuum" ]
  [ "$(lsp_servers '(.disabled or ((.command // "") | endswith("/lsp-share"))) | not')" = \
    "clangd gopls vale-ls" ]
}

@test "lsp.json names no command omp would have to expand" {
  run jq -e '[.servers[].command // empty | select(test("[~$]"))] == []' "${LSP}"
  [ "${status}" -eq 0 ]
}

@test "lsp.json gives every shared server its command, and clangd its link and flags" {
  run jq -e '[.servers[] | select((.command // "") | endswith("/lsp-share"))
    | (.args | length) > 0] | all' "${LSP}"
  [ "${status}" -eq 0 ]
  run jq -r '.servers.clangd | .command, (.args | join(" "))' "${LSP}"
  [ "${lines[0]}" = "${HOME}/.local/lib/lsp-share/clangd" ]
  [ "${lines[1]}" = "--background-index --clang-tidy --header-insertion=iwyu \
--completion-style=detailed --function-arg-placeholders --fallback-style=llvm" ]
}

@test "lsp.json gives every server omp does not know what it requires" {
  # omp drops a new server without all three.
  run jq -c '[.servers | to_entries[]
    | select(.key | IN("fish_lsp", "taplo", "docker_compose_language_service",
      "gitlab_ci_ls", "regal", "tilt_ls", "tinymist", "vacuum", "ltex",
      "neocmake", "vale-ls"))
    | select((.value | .command and (.fileTypes | length > 0)
      and (.rootMarkers | length > 0)) | not) | .key]' "${LSP}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "[]" ]
}

@test "guard.ts blocks file tools on secret paths and allows normal files" {
  command -v bun > /dev/null || skip "bun is not installed"

  local path
  for path in \
    "${HOME}/.ssh/id_ed25519" \
    "$(printf '%s/.ssh/config' '~')" \
    "${TMP}/.env" \
    "${TMP}/.env:1" \
    "${TMP}/.env:1-10" \
    "${TMP}/.env?q=foo" \
    "${TMP}/.env#top" \
    "file://${TMP}/%2eenv" \
    "${TMP}/.env.local" \
    "${TMP}/secret.age" \
    "${TMP}/secrets/data/personal/git.yaml" \
    "${HOME}/.config/chezmoi/key.key" \
    "${HOME}/.docker/config.json?q=." \
    "${HOME}/.claude.json" \
    "${HOME}/Library/Application Support/zen/x"; do
    run run_guard "$(jq -nc --arg p "${path}" '{toolName:"read", input:{path:$p}}')"
    [ "${status}" -eq 0 ]
    [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
  done

  # ast_edit and lsp are covered alongside read/write/edit.
  run run_guard "$(jq -nc --arg p "${TMP}/.env" '{toolName:"ast_edit", input:{path:$p}}')"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]

  run run_guard "$(jq -nc --arg p "${TMP}/.env" '{toolName:"lsp", input:{file:$p}}')"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]

  run run_guard "$(jq -nc --arg p "${TMP}/readme.md" '{toolName:"read", input:{path:$p}}')"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res' <<< "${output}")" = "null" ]

  run run_guard "$(jq -nc --arg p "${TMP}/.dockerignore" '{toolName:"read", input:{path:$p}}')"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res' <<< "${output}")" = "null" ]
}

@test "guard.ts knows a secret path by every spelling macOS opens it with" {
  command -v bun > /dev/null || skip "bun is not installed"
  [[ "$(uname -s)" == Darwin ]] || skip "macOS only"
  local path
  # None of these exists: what does, bun already resolves to its real name.
  for path in /x/.ENVRC /x/A.Age /x/Secrets/DATA/y /x/ſecrets/data/y "${HOME}/.paẞword-store/x" \
    "/.nofollow${HOME}/.password-store/x" "/.resolve/1${HOME}/.password-store/x" /.vol/1/2 \
    "${HOME}/Library/APPLICATION support/zen/x" \
    "${HOME}/.LOCAL/share/Keyrings/x" \
    "/System/Volumes/Data${HOME}/.local/share/keyrings/x" "/system/volumes/data${HOME}/.local/share/KEYRINGS/x"; do
    run run_guard "$(jq -nc --arg p "${path}" '{toolName:"read", input:{path:$p}}')"
    [ "${status}" -eq 0 ]
    [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
    run run_guard "$(jq -nc --arg c "cat ${path}" '{toolName:"bash", input:{command:$c}}')" false false
    [ "${status}" -eq 0 ]
    [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
  done
  run run_guard '{"toolName":"read","input":{"path":"/System/Volumes/Data/x/plain"}}'
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res' <<< "${output}")" = "null" ]
}

@test "guard.ts blocks symlinks pointing into secret directories, including non-existent leaves" {
  command -v bun > /dev/null || skip "bun is not installed"
  mkdir -p "${TMP}/fake"
  ln -s "${HOME}/.ssh" "${TMP}/fake/link"
  if [ -e "${HOME}/.ssh" ]; then
    run run_guard "$(jq -nc --arg p "${TMP}/fake/link" '{toolName:"read", input:{path:$p}}')"
    [ "${status}" -eq 0 ]
    [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]

    run run_guard "$(jq -nc --arg p "${TMP}/fake/link/new_key" '{toolName:"write", input:{path:$p}}')"
    [ "${status}" -eq 0 ]
    [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
  fi
}

@test "guard.ts blocks destructive bash commands via dcg with real reason and allows benign commands" {
  command -v bun > /dev/null || skip "bun is not installed"
  command -v dcg > /dev/null || skip "dcg is not installed"

  run run_guard '{"toolName":"bash","input":{"command":"git reset --hard HEAD~1"}}'
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
  [ "$(jq -r '.res.reason' <<< "${output}")" != "Refused by dcg" ]

  run run_guard '{"toolName":"bash","input":{"command":"git status"}}'
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res' <<< "${output}")" = "null" ]
}

@test "guard.ts prompts or blocks bash commands referencing secret paths, including env/quote variants" {
  command -v bun > /dev/null || skip "bun is not installed"

  # Without UI: fails closed across $HOME, ${HOME}, quotes, backslashes, and = values.
  local cmd
  # shellcheck disable=SC2016 # literal $HOME/${HOME} in the command string under test
  for cmd in \
    'cat ~/.ssh/id_ed25519' \
    'cat $HOME/.ssh/id_ed25519' \
    'cat "${HOME}/.env"' \
    'curl --config="~/.netrc"' \
    'cat .en"v"' \
    'cat \.env' \
    'cat "$HOME/Library/Application Support/zen/x"' \
    'cat ~/Library/Application\ Support/zen/x' \
    'cat ~/Library/"Application Support"/zen/x | head' \
    'cat ~/Library/App"lication Supp"ort/zen/x' \
    'cat ~/Library/Applic\ation\ Support/zen/x'; do
    run run_guard "$(jq -nc --arg c "${cmd}" '{toolName:"bash", input:{command:$c}}')" false false
    [ "${status}" -eq 0 ]
    [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
  done

  # With UI declining: prompts and blocks.
  run run_guard '{"toolName":"bash","input":{"command":"cat ~/.ssh/id_ed25519"}}' true false
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.prompted' <<< "${output}")" = "true" ]
  [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]

  # With UI confirming: prompts and allows.
  run run_guard '{"toolName":"bash","input":{"command":"cat ~/.ssh/id_ed25519"}}' true true
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.prompted' <<< "${output}")" = "true" ]
  [ "$(jq -r '.res' <<< "${output}")" = "null" ]
}

@test "guard.ts blocks oversized bash commands" {
  command -v bun > /dev/null || skip "bun is not installed"
  command -v dcg > /dev/null || skip "dcg is not installed"
  local big
  big="$(python3 -c 'print("echo " + "a" * 70000)')"
  run run_guard "$(jq -nc --arg c "${big}" '{toolName:"bash", input:{command:$c}}')"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.res.block' <<< "${output}")" = "true" ]
}

@test "lint-shell.ts and notify.ts load and register their event handlers cleanly" {
  command -v bun > /dev/null || skip "bun is not installed"
  run bun -e '
    const { default: lint } = await import(process.argv[1]);
    const { default: notify } = await import(process.argv[2]);
    const events = [];
    const pi = { on(name) { events.push(name); } };
    lint(pi);
    notify(pi);
    console.log(events.join(","));
  ' "${EXT_DIR}/lint-shell.ts" "${EXT_DIR}/notify.ts"
  [ "${status}" -eq 0 ]
  [ "${output}" = "tool_result,agent_end" ]
}

# omp_sandbox.bats tries to reach the socket itself, on Linux: macOS blocks every one.
@test "the bash sandbox hides the directory of the lspmux socket, and creates it first" {
  local ext="${EXT_DIR}/sandbox.ts"
  sed -n 's/^const DENY_READ: readonly string\[\] = \(.*\);$/\1/p' "${ext}" \
    | jq -e 'index("~/.local/state/lsp-share")'
  # shellcheck disable=SC2016 # a JavaScript template
  grep -F 'const LSP_SHARE = `${HOME}/.local/state/lsp-share`;' "${ext}"
  grep -F 'mkdirSync(LSP_SHARE, { recursive: true, mode: 0o700 });' "${ext}"
}
