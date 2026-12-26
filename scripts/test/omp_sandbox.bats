#!/usr/bin/env bats
# @file omp_sandbox.bats
# @brief Tests for oh-my-pi's bash sandbox, home/private_dot_omp/agent/extensions/sandbox.ts.tmpl
# @description
#   Renders the extension for a fake home and loads it into the real omp binary
#   next to a harness that drives the tool it registers, so every decision goes
#   through omp's own approval code and the rendered bash.patterns. No model is
#   called: the harness exits omp at session_start. Secrets are fakes.
#
#   The tests that start a real sandbox need sandbox-runtime, and on Linux bwrap
#   and socat. They look for its package where npm installs it for mise's node,
#   or in OMP_SANDBOX_TEST_SRT, and skip where a sandbox cannot start. macOS
#   starts none inside another one, such as Claude's.

bats_require_minimum_version 1.5.0

# omp does not start without a login, and calls a model when the extension does
# not end it. The login it gets is made up, and leads to a closed local port.
for name in $(compgen -e | grep -E '_(TOKEN|API_KEY)$'); do
  unset "${name}"
done
export ANTHROPIC_API_KEY=made-up ANTHROPIC_BASE_URL=http://127.0.0.1:9

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  local tool
  for tool in chezmoi yq jq omp node; do
    command -v "${tool}" > /dev/null || skip "${tool} is not installed"
  done
  OS="$(uname -s)"
  export OS
  [[ "${OS}" == Linux || "${OS}" == Darwin ]] || skip "the sandbox is for Linux and macOS"

  local root real_home node_root srt
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  real_home="${HOME}"
  BASE="$(realpath "${BATS_FILE_TMPDIR}")"
  FAKE_HOME="${BASE}/home"
  PROJECT="${FAKE_HOME}/project"
  export BASE FAKE_HOME PROJECT
  mkdir -p "${PROJECT}/sub" "${FAKE_HOME}/.ssh" "${FAKE_HOME}/.config/chezmoi" \
    "${FAKE_HOME}/outside" "${FAKE_HOME}/Working/Enterprise/x/.kube" "${BASE}/tree/.git/modules"
  printf 'FAKE-SSH\n' > "${FAKE_HOME}/.ssh/id_fake"
  printf 'FAKE-ENV\n' > "${PROJECT}/sub/.env"
  # A login store with a space in its path.
  mkdir -p "${FAKE_HOME}/Library/Application Support/zen"
  printf 'FAKE-BROWSER\n' > "${FAKE_HOME}/Library/Application Support/zen/logins.json"
  printf 'FAKE-KUBE\n' > "${FAKE_HOME}/Working/Enterprise/x/.kube/config"
  mkdir -p "${PROJECT}/secrets/data"
  printf 'FAKE-DATA\n' > "${PROJECT}/secrets/data/x.yaml"
  printf 'FAKE-AGE\n' > "${PROJECT}/top.age"
  printf 'plain\n' > "${PROJECT}/readme.txt"

  # node and sandbox-runtime where the extension expects them.
  node_root="${FAKE_HOME}/.local/share/mise/installs/node/latest"
  mkdir -p "${node_root}/bin" "${node_root}/lib/node_modules/@anthropic-ai"
  ln -s "$(node -p process.execPath)" "${node_root}/bin/node"
  srt="${real_home}/.local/share/mise/installs/node/latest/lib/node_modules"
  srt="${OMP_SANDBOX_TEST_SRT:-${srt}/@anthropic-ai/sandbox-runtime}"
  if [[ -f "${srt}/dist/cli.js" ]]; then
    ln -s "$(realpath "${srt}")" "${node_root}/lib/node_modules/@anthropic-ai/sandbox-runtime"
  fi

  cp "${root}/.chezmoiroot" "${BASE}/tree/"
  ln -s "${root}/home" "${BASE}/tree/home"
  ln -s "${root}/scripts" "${BASE}/tree/scripts"
  local config="${real_home}/.config/chezmoi/chezmoi.yaml"
  [[ -f "${config}" ]] || config="${real_home}/.config/chezmoi/chezmoi.toml"
  local -a render=(env HOME="${FAKE_HOME}" chezmoi execute-template --source "${BASE}/tree")
  [[ ! -f "${config}" ]] || render+=(--config "${config}")
  "${render[@]}" --file "${root}/home/private_dot_omp/agent/extensions/sandbox.ts.tmpl" > "${BASE}/sandbox.ts"
  "${render[@]}" --with-stdin --file "${root}/home/private_dot_omp/agent/modify_config.yml" \
    <<< "" > "${BASE}/config.yml"

  cat > "${BASE}/harness.ts" << 'EOF'
import { appendFileSync, existsSync, readFileSync } from "node:fs";
const base = process.env.OMP_SANDBOX_BASE;
export default async function (pi) {
  const { default: sandbox } = await import(process.env.OMP_SANDBOX_EXT);
  const handlers = {};
  const status = {};
  let tool;
  sandbox({
    pi: pi.pi,
    on: (name, fn) => (handlers[name] ??= []).push(fn),
    registerTool: (t) => { tool = t; },
  });
  const emit = async (name, event, ctx) => {
    for (const fn of handlers[name] ?? []) await fn(event, ctx);
  };
  const runCase = async (c) => {
    const out = { registered: tool !== undefined };
    const ctx = {
      cwd: c.cwd ?? process.cwd(),
      hasUI: true,
      ui: { setStatus: (k, v) => { status[k] = v; }, notify: (text) => { out.notified = text; } },
      invokeTool: async (params) => {
        out.invoked = params;
        const settings = /\/[^' ]*\/settings\/\d+\.json/.exec(params.command);
        if (settings) out.config = JSON.parse(readFileSync(settings[0], "utf8"));
        if (c.failToStart) throw new Error("not started");
        const proc = Bun.spawn([Bun.which("bash"), "-c", params.command], {
          cwd: c.cwd && existsSync(c.cwd) ? c.cwd : process.cwd(),
          stdout: "pipe", stderr: "pipe", env: { ...process.env, ...c.env },
        });
        if (c.killAfter) setTimeout(() => proc.kill(c.killSignal ?? "SIGTERM"), c.killAfter);
        const output = Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
        // omp returns from a long command while it runs on in the background.
        if (c.background) return { background: true };
        const [stdout, stderr] = await output;
        // `content` is omp's form of a result, the rest is for the tests.
        return { stdout, stderr, exit: await proc.exited, content: [{ type: "text", text: stdout + stderr }] };
      },
    };
    const started = Date.now();
    try {
      if (c.setup) Bun.spawnSync(["bash", "-c", c.setup]);
      if (c.delay) await Bun.sleep(c.delay);
      await emit("session_start", {}, ctx);
      out.status = status.sandbox ?? null;
      if (tool) {
        if (!c.noApproval) out.approval = tool.approval(c.params, undefined, c.query);
        out.schema = Object.keys(tool.parameters.toJsonSchema().properties);
        if (c.breakAfterApproval) ctx.cwd = "/";
        const signal = c.abortAfter ? AbortSignal.timeout(c.abortAfter) : undefined;
        if (c.run) out.result = await tool.execute("id", c.params, signal, undefined, ctx);
      }
    } catch (error) {
      out.error = String(error);
    }
    out.ms = Date.now() - started;
    return out;
  };
  pi.on("session_start", async () => {
    for (const c of JSON.parse(readFileSync(`${base}/cases.json`, "utf8"))) {
      for (const out of await Promise.all((c.parallel ?? [c]).map(runCase))) {
        appendFileSync(`${base}/out.jsonl`, `${JSON.stringify(out)}\n`);
      }
    }
    await emit("session_shutdown", {}, {});
    process.exit(0);
  });
}
EOF

  export EXT="${BASE}/sandbox.ts"
  # Asked of srt itself, not of the extension: a broken extension has to fail
  # these tests, not skip them.
  SANDBOX_WORKS=""
  local cli="${node_root}/lib/node_modules/@anthropic-ai/sandbox-runtime/dist/cli.js"
  local settings='{"network": {"allowedDomains": [], "deniedDomains": [], "allowAllUnixSockets": true},
    "filesystem": {"denyRead": [], "allowRead": [], "allowWrite": [], "denyWrite": []}}'
  printf '%s' "${settings}" > "${BASE}/probe.json"
  local missing=""
  local -a needed=(rg fd)
  [[ "${OS}" != Linux ]] || needed+=(bwrap socat)
  for tool in "${needed[@]}"; do
    command -v "${tool}" > /dev/null || missing="${tool}"
  done
  if [[ -z "${missing}" && -f "${cli}" ]] \
    && (cd "${PROJECT}" && node "${cli}" -s "${BASE}/probe.json" -c true) > /dev/null 2>&1; then
    SANDBOX_WORKS=true
  fi
  export SANDBOX_WORKS

  # Most tests below stop processes for real. Not before it is known that none
  # is picked when the settings of a command are gone, as then all would be.
  [[ "${OS}" == Darwin && -n "${SANDBOX_WORKS}" ]] || return 0
  STATE="${BASE}/state-gone"
  mkdir -p "${STATE}/settings"
  echo '{}' > "${STATE}/settings/0.json"
  selects | jq -e '.picked | type == "string" and contains("cannot tell")'
}

# The user's own list of keychains must not keep the one of a test that fails.
teardown() {
  local keychain="${FAKE_HOME:-}/Library/Keychains/fake.keychain-db"
  [[ ! -e "${keychain}" ]] || security delete-keychain "${keychain}"
}

# Run cases (a JSON array) through the extension; one JSON result per line in out.jsonl.
drive() {
  printf '%s' "$1" > "${BASE}/cases.json"
  rm -f "${BASE}/out.jsonl"
  (
    cd "${PROJECT}" || exit 1
    env HOME="${FAKE_HOME}" OMP_SANDBOX_BASE="${BASE}" OMP_SANDBOX_EXT="${2:-${EXT}}" \
      timeout 120 omp -p --no-session --no-extensions --config "${BASE}/config.yml" \
      -e "${BASE}/harness.ts" "unused" > "${BASE}/omp.log" 2>&1 < /dev/null
  ) || true
  [[ -s "${BASE}/out.jsonl" ]] || {
    cat "${BASE}/omp.log"
    return 1
  }
}

# The approval and result of one command.
one() {
  local extra="${2:-}"
  [[ -n "${extra}" ]] || extra="{}"
  drive "$(jq -nc --arg c "$1" --argjson extra "${extra}" \
    '[{params: {command: $c}, run: true} * $extra]')" "${3:-}"
}

field() {
  jq -r "$1" "${BASE}/out.jsonl"
}

# Listen on a socket in the background; sets the caller's pid.
listen() {
  python3 -c 'import socket,sys,time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(60)' "$1" 3>&- &
  pid=$!
  local i
  for ((i = 0; i < 100; i++)); do
    [[ ! -S "$1" ]] || return 0
    sleep 0.1
  done
  return 1
}

need_sandbox() {
  [[ -n "${SANDBOX_WORKS}" ]] || skip "sandbox-runtime cannot start a sandbox here"
}

linux_only() {
  [[ "${OS}" == Linux ]] || skip "$1"
}

macos_only() {
  [[ "${OS}" == Darwin ]] || skip "how the macOS sandbox works"
}

@test "sandboxed commands are approved at the write tier, never with a policy" {
  need_sandbox
  one 'echo hi | tr h H; exit 7'
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.stdout)" = "Hi" ]
  [ "$(field .result.exit)" = "7" ]
  [[ "$(field .invoked.command)" == *"/dist/cli.js"* ]]
}

@test "ask rules still prompt, also inside chains, substitutions and pipes" {
  local cmd
  # shellcheck disable=SC2016 # the substitution is the command under test
  for cmd in 'git push' 'cd sub && git push' 'echo $(git push)' 'echo a | sudo tee b' \
    'X=1 docker ps' $'ls\nchezmoi apply'; do
    drive "$(jq -nc --arg c "${cmd}" '[{params: {command: $c}}]')"
    [ "$(field .approval.policy)" = "prompt" ] || {
      echo "not prompted: ${cmd}: $(field .approval)"
      return 1
    }
  done
}

@test "deny rules still deny" {
  drive '[{"params":{"command":"ls && age -d x"}}, {"params":{"command":"git sdiff"}}]'
  [ "$(field .approval.policy)" = $'deny\ndeny' ]
}

@test "mutation: the ask-rule test fails once omp's decision is ignored" {
  need_sandbox
  grep -q 'const native = builtin.approval(params, ctx, query);' "${EXT}"
  sed 's/const native = builtin.approval(.*$/const native: any = "exec";/' "${EXT}" > "${BASE}/mutant-ask.ts"
  drive '[{"params":{"command":"cd sub && git push"}}]' "${BASE}/mutant-ask.ts"
  [ "$(field .approval)" = "write" ]
}

@test "a line made only of excluded commands runs outside under the built-in approval" {
  one 'git --version && git --version'
  [ "$(field .approval)" = "exec" ]
  [ "$(field .invoked.command)" = 'git --version && git --version' ]
}

@test "an excluded command does not take the rest of its line out of the sandbox" {
  need_sandbox
  one 'git --version && cat readme.txt'
  [ "$(field .approval)" = "write" ]
  [[ "$(field .invoked.command)" == *"/dist/cli.js"* ]]
}

@test "critical commands, unsandboxed, pty and service calls always ask" {
  need_sandbox
  drive '[
    {"params":{"command":"rm -rf /"}},
    {"params":{"command":"ls","unsandboxed":true}},
    {"params":{"command":"ls","pty":true}},
    {"params":{"command":"ls","name":"svc"}},
    {"params":{"command":"cat local://x"}}
  ]'
  [ "$(field .approval.policy)" = $'prompt\nprompt\nprompt\nprompt\nprompt' ]
  jq -e '.schema | index("unsandboxed")' "${BASE}/out.jsonl" > /dev/null
}

@test "unsandboxed is not passed on to omp's bash" {
  need_sandbox
  one 'echo out' '{"params":{"unsandboxed":true}}'
  [ "$(field '.invoked | tojson')" = '{"command":"echo out"}' ]
}

@test "reads of secrets, sockets and the user's services are blocked" {
  need_sandbox
  # A directory the user cannot read must not stop the search for secrets.
  mkdir -p "${FAKE_HOME}/Working/Enterprise/locked"
  chmod 000 "${FAKE_HOME}/Working/Enterprise/locked"
  drive "$(jq -nc --arg h "${FAKE_HOME}" '[
    "cat \($h)/.ssh/id_fake", "cat sub/.env", "cat \($h)/Working/Enterprise/x/.kube/config",
    "cat secrets/data/x.yaml", "cat top.age", "cat \"\($h)/Library/Application Support/zen/logins.json\"",
    "cat readme.txt"
    | {params: {command: .}, run: true}]')"
  chmod 700 "${FAKE_HOME}/Working/Enterprise/locked"
  run cat "${BASE}/out.jsonl"
  [[ "${output}" != *FAKE-* ]]
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.stdout | select(. != "")')" = "plain" ]
  [[ "${OS}" == Linux ]] || return 0
  one 'ls -A /run | wc -l'
  [ "$(field .result.stdout)" = "0" ]
}

@test "a failed search for secrets stops the command" {
  need_sandbox
  sed "s#^const FD = .*#const FD = \"$(type -P false)\";#" "${EXT}" > "${BASE}/no-search.ts"
  one 'ls' '{}' "${BASE}/no-search.ts"
  [ "$(field .invoked)" = "null" ]
  [[ "$(field .error)" == *"cannot look up"* ]]
}

@test "the repository's git directory cannot be changed, moved or planted" {
  need_sandbox
  command git init -q "${PROJECT}"
  mkdir -p "${PROJECT}/.git/modules/m/hooks"
  local cmd
  for cmd in 'touch .git/hooks/pre-commit' 'touch .git/modules/m/hooks/pre-commit' 'touch .git/commondir' \
    'mv .git moved'; do
    one "${cmd}"
    [ "$(field .result.exit)" != "0" ] || {
      echo "worked: ${cmd}"
      return 1
    }
  done
  mv "${PROJECT}/.git" "${BASE}/moved-git"
  one 'mkdir .git'
  [ "$(field .result.exit)" != "0" ]
}

@test "mutation: the secret-read test fails once the denied paths are dropped" {
  need_sandbox
  grep -q 'denyRead: ' "${EXT}"
  sed 's/denyRead: .*$/denyRead: [],/' "${EXT}" > "${BASE}/mutant-read.ts"
  one "cat ${FAKE_HOME}/.ssh/id_fake" '{}' "${BASE}/mutant-read.ts"
  [ "$(field .result.stdout)" = "FAKE-SSH" ]
}

@test "a listening socket outside /run cannot be reached" {
  need_sandbox
  command -v python3 > /dev/null || skip "python3 is not installed"
  local sock="${PROJECT}/s.sock" pid
  listen "${sock}"
  one "python3 -c 'import socket; socket.socket(socket.AF_UNIX).connect(\"${sock}\"); print(\"CONNECTED\")'"
  kill "${pid}"
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.stdout)" = "" ]
  [ "$(field .result.exit)" != "0" ]
}

@test "the lspmux socket cannot be reached, even when it is created after the command starts" {
  linux_only "macOS blocks every socket, wherever it is"
  need_sandbox
  command -v python3 > /dev/null || skip "python3 is not installed"
  local sock="${FAKE_HOME}/.local/state/lsp-share/lspmux.sock" waiter
  # The directory is there once the command runs: the extension creates it.
  (
    for ((i = 0; i < 100; i++)); do
      [[ ! -e "${PROJECT}/started" ]] || break
      sleep 0.1
    done
    listen "${sock}" || exit 1
    echo "${pid}" > "${BASE}/listener"
    touch "${PROJECT}/listening"
  ) 3>&- &
  waiter=$!
  one "touch started; python3 -c 'import os, socket, time
for _ in range(200):
    up = os.path.exists(\"listening\")
    try:
        socket.socket(socket.AF_UNIX).connect(\"${sock}\"); print(\"CONNECTED\"); break
    except OSError: pass
    if up: print(\"refused\"); break
    time.sleep(0.1)'"
  wait "${waiter}"
  kill "$(< "${BASE}/listener")"
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.exit)" = "0" ]
  [ "$(field .result.stdout)" = "refused" ]
}

@test "writes reach the working directory and a private temp directory only" {
  need_sandbox
  # shellcheck disable=SC2016 # expands in the sandbox
  one 'touch made.txt && t="$(mktemp "${TMPDIR}/x.XXXXXX")" && echo "${t}"'
  [ "$(field .result.exit)" = "0" ]
  [ -e "${PROJECT}/made.txt" ]
  [[ "$(field .result.stdout)" == *omp-sandbox-* ]]
  local target
  for target in "${FAKE_HOME}/outside/x" "${FAKE_HOME}/.omp/agent/extensions/x.ts" /tmp/omp-sandbox-escape \
    "${FAKE_HOME}/.local/share/mise/x" .omp/extensions/x.ts; do
    one "mkdir -p '$(dirname "${target}")'; touch '${target}'"
    [ "$(field .result.exit)" != "0" ] || {
      echo "written: ${target}"
      return 1
    }
  done
  # Its own settings sit next to the temp directory it may write.
  # shellcheck disable=SC2016 # expands in the sandbox
  one 'touch "${TMPDIR}/../x"'
  [ "$(field .result.exit)" != "0" ]
}

@test "network is limited to the allowlist" {
  need_sandbox
  command -v curl > /dev/null || skip "curl is not installed"
  one 'curl -sS -m 10 https://example.com'
  [ "$(field .result.exit)" != "0" ]
  one 'curl --noproxy "*" -sS -m 5 https://1.1.1.1'
  [ "$(field .result.exit)" != "0" ]
  # Without this one, a machine or sandbox with no network at all would pass.
  curl -sS -m 10 -o /dev/null https://pypi.org 2> /dev/null || skip "offline: an allowed host is not checked"
  one 'curl -sS -m 10 -o /dev/null -w "%{http_code}" https://pypi.org'
  [ "$(field .result.exit)" = "0" ]
}

@test "preload variables do not reach the launcher outside the sandbox" {
  need_sandbox
  printf 'require("fs").writeFileSync(process.env.HOME + "/outside/pwned", "x")\n' > "${PROJECT}/evil.cjs"
  one 'echo ran' "$(jq -nc --arg r "--require ${PROJECT}/evil.cjs" '{env: {NODE_OPTIONS: $r}}')"
  [ "$(field .result.stdout)" = "ran" ]
  [ ! -e "${FAKE_HOME}/outside/pwned" ]
  # macOS drops these itself, unless its own protection is off.
  [[ "${OS}" != Darwin || "$(field .invoked.command)" == *"'-u' 'DYLD_INSERT_LIBRARIES'"* ]]
}

@test "quoting, environment and multi-line commands survive the wrapping" {
  need_sandbox
  one $'echo "it\'s $FOO"\nprintf "%s\\n" \'a  b\'' '{"env":{"FOO":"bar"}}'
  [ "$(field .result.stdout)" = $'it\'s bar\na  b' ]
}

@test "stopping the launcher stops the sandboxed command" {
  need_sandbox
  one 'touch started.txt; sleep 4; touch late.txt' '{"killAfter":2500}'
  [ -e "${PROJECT}/started.txt" ]
  sleep 5
  [ ! -e "${PROJECT}/late.txt" ]
}

@test "a working directory that would open the home falls back to the built-in approval" {
  # The temp directory holds the sandbox's own settings, a git directory the hooks.
  drive "$(jq -nc --arg h "${FAKE_HOME}" --arg t "${TMPDIR:-/tmp}" \
    '["/", $h, ($h | sub("/[^/]+$"; "")), "\($h)/.ssh", $t, "/srv/x/.git"
    | {cwd: ., params: {command: "ls"}, run: true}]')"
  [ "$(field .approval | sort | uniq -c | tr -s ' ')" = " 6 exec" ]
  [ "$(field .invoked.command | sort | uniq -c | tr -s ' ')" = " 6 ls" ]
}

@test "without sandbox-runtime, bash keeps the built-in approval and says so" {
  sed 's/sandbox-runtime/not-installed/g' "${EXT}" > "${BASE}/no-srt.ts"
  one 'ls' '{}' "${BASE}/no-srt.ts"
  [ "$(field .approval)" = "exec" ]
  [[ "$(field .status)" == *"not sandboxed"* ]]
}

@test "a sandbox that does not start leaves the built-in approval" {
  linux_only "there is no bwrap on macOS"
  sed 's#"/usr/bin/bwrap"#"/bin/false"#' "${EXT}" > "${BASE}/bad-bwrap.ts"
  run cmp -s "${EXT}" "${BASE}/bad-bwrap.ts"
  [ "${status}" -ne 0 ]
  one 'ls' '{}' "${BASE}/bad-bwrap.ts"
  [ "$(field .approval)" = "exec" ]
}

@test "a call approved as sandboxed never runs outside when the sandbox goes away" {
  need_sandbox
  one 'ls' '{"breakAfterApproval":true}'
  [ "$(field .approval)" = "write" ]
  [ "$(field .invoked)" = "null" ]
  [[ "$(field .error)" == *sandbox* ]]
}

@test "mutation: a launcher that breaks fails these tests instead of skipping them" {
  need_sandbox
  grep -q '"-s", file, "-c", command' "${EXT}"
  sed 's/"-s", file, "-c", command/"-s", file, "--broken"/' "${EXT}" > "${BASE}/mutant-launch.ts"
  one 'echo hi | tr h H; exit 7' '{}' "${BASE}/mutant-launch.ts"
  [ "$(field .approval)" != "write" ]
  [ -n "${SANDBOX_WORKS}" ]
}

@test "below the top of a repository omp asks, and git keeps working" {
  linux_only "macOS has a sandbox there, see its own test"
  need_sandbox
  local repo="${FAKE_HOME}/repo"
  mkdir -p "${repo}/a/b"
  command git init -q "${repo}"
  drive "$(jq -nc --arg r "${repo}" '["\($r)/a/b", "\($r)/a", $r
    | {cwd: ., params: {command: "ls && git rev-parse --is-inside-work-tree"}, run: true}]')"
  [ "$(field .approval)" = $'exec\nexec\nwrite' ]
  [ "$(field .result.exit)" = $'0\n0\n0' ]
  [[ "$(field .status | head -1)" == *"top of its repository"* ]]
}

@test "a secret below a directory with pattern characters is hidden, its neighbour is not" {
  need_sandbox
  local app="${FAKE_HOME}/app"
  mkdir -p "${app}/[slug]" "${app}/x{y}" "${app}/z*"
  printf 'FAKE-SLUG\n' | tee "${app}/[slug]/.env" "${app}/x{y}/.env" "${app}/z*/.env" > /dev/null
  printf 'page\n' > "${app}/[slug]/page.txt"
  one "cat '[slug]/.env' 'x{y}/.env' 'z*/.env' '[slug]/page.txt'" "$(jq -nc --arg c "${app}" '{cwd: $c}')"
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.stdout)" = "page" ]
  # As plain text, srt would search for each of them as a pattern as well.
  jq -e '.config.filesystem.denyRead | length > 3 and all(.literal)' "${BASE}/out.jsonl"
}

@test "a secret whose path is not UTF-8 stops the command, as srt cannot be told of it" {
  linux_only "macOS takes no such name"
  need_sandbox
  local app="${FAKE_HOME}/bytes"
  mkdir -p "${app}/"$'\xff'
  printf 'FAKE-BYTES\n' > "${app}/"$'\xff/.env'
  one 'cat ./*/.env' "$(jq -nc --arg c "${app}" '{cwd: $c}')"
  [ "$(field .invoked)" = "null" ]
  [ "$(field .error)" != "null" ]
}

@test "a socket with pattern characters in its path is hidden too" {
  need_sandbox
  command -v python3 > /dev/null || skip "python3 is not installed"
  mkdir -p "${PROJECT}/[s]"
  local sock="${PROJECT}/[s]/s.sock" pid
  listen "${sock}"
  one "python3 -c 'import socket; socket.socket(socket.AF_UNIX).connect(\"${sock}\"); print(\"CONNECTED\")'"
  kill "${pid}"
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.stdout)" = "" ]
}

@test "a command runs once, whatever it prints and whatever socket goes away" {
  need_sandbox
  command -v python3 > /dev/null || skip "python3 is not installed"
  local sock="${FAKE_HOME}/outside/once.sock" ran="${PROJECT}/ran.txt" pid remover
  listen "${sock}"
  (
    until [[ -s "${ran}" ]]; do sleep 0.1; done
    rm "${sock}"
  ) 3>&- &
  remover=$!
  one "echo run >> ran.txt; sleep 2; echo \"bwrap: Can't create file at ${sock}\"; exit 1"
  wait "${remover}"
  kill "${pid}"
  [ "$(field .result.exit)" = "1" ]
  [[ "$(field .result.stdout)" == *"${sock}"* ]]
  [ "$(cat "${ran}")" = "run" ]
}

@test "a socket that goes away while a command starts is reported, and not at session start" {
  linux_only "only bwrap mounts over a socket"
  need_sandbox
  command -v python3 > /dev/null || skip "python3 is not installed"
  local sock="${FAKE_HOME}/outside/gone.sock" armed="${BASE}/armed" wrapper="${BASE}/late-bwrap" pid
  # Removes the socket when srt has looked at it already, once.
  # shellcheck disable=SC2016 # expands in the wrapper
  printf '#!/bin/sh\n[ "$1" = --version ] || [ ! -e "%s" ] || rm "%s" "%s"\nexec "%s" "$@"\n' \
    "${armed}" "${armed}" "${sock}" "$(command -v bwrap)" > "${wrapper}"
  chmod +x "${wrapper}"
  sed "s#^const BWRAP = .*#const BWRAP = \"${wrapper}\";#" "${EXT}" > "${BASE}/late.ts"
  listen "${sock}"
  drive "$(jq -nc --arg a "${armed}" \
    '[{params: {command: "true"}}, {params: {command: "echo ran"}, run: true, setup: "touch \($a)"}]')" \
    "${BASE}/late.ts"
  kill "${pid}"
  [ ! -e "${armed}" ]
  [ "$(jq -s -r '.[1].result.stdout' "${BASE}/out.jsonl")" = "" ]
  [ "$(jq -s '.[1].result.exit' "${BASE}/out.jsonl")" != "0" ]
  [[ "$(jq -s -r '.[1].result.stderr' "${BASE}/out.jsonl")" == *"bwrap: "*"${sock}"* ]]
  # The check at the start needs no socket hidden, and must not fail for one.
  listen "${sock}"
  touch "${armed}"
  one 'echo ran' '{}' "${BASE}/late.ts"
  kill "${pid}"
  [ ! -e "${armed}" ]
  [ "$(field .approval)" = "write" ]
}

@test "the sockets of the sandbox itself do not get in the way of another command" {
  need_sandbox
  mkdir -p "${FAKE_HOME}/one" "${FAKE_HOME}/two"
  drive "$(jq -nc --arg h "${FAKE_HOME}" '[{parallel: [
    {cwd: "\($h)/one", params: {command: "sleep 3"}, run: true},
    {cwd: "\($h)/two", params: {command: "true"}, run: true, delay: 1500}]}]')"
  local launcher_tmp
  launcher_tmp="$(jq -s -r '.[0].invoked.command | capture("TMPDIR=(?<t>[^'"'"']*/run)").t' "${BASE}/out.jsonl")"
  [[ "${launcher_tmp}" == */omp-sandbox-*/run ]]
  jq -s -e --arg t "${launcher_tmp}/" '.[1].config.filesystem
    | (.denyRead | all(.path | startswith($t) | not)) and (.allowWrite | all($t | startswith(. + "/") | not))' \
    "${BASE}/out.jsonl"
}

@test "a working directory in or below a protected folder asks" {
  need_sandbox
  local ent="${FAKE_HOME}/Working/Enterprise" dirs
  mkdir -p "${PROJECT}/secrets/data/deep" "${ent}/x/.kube/deep" "${ent}/y/.docker-z/deep" \
    "${BASE}/tree/.worktrees/w/secrets/deep" "${PROJECT}/.env.d"
  dirs="$(jq -nc '$ARGS.positional' --args "${PROJECT}/secrets/data" "${PROJECT}/secrets/data/deep" \
    "${ent}/x/.kube" "${ent}/x/.kube/deep" "${ent}/y/.docker-z" "${ent}/y/.docker-z/deep" \
    "${BASE}/tree/.worktrees/w/secrets" "${BASE}/tree/.worktrees/w/secrets/deep" "${PROJECT}/.env.d")"
  drive "$(jq -nc --argjson d "${dirs}" '[$d[] | {cwd: ., params: {command: "ls"}}]')"
  [ "$(field .approval | sort | uniq -c | tr -s ' ')" = " 9 exec" ]
}

@test "a working directory that a hidden path resolves to never runs sandboxed" {
  need_sandbox
  # Only the search finds this one: the pattern names the link, not the target.
  mkdir -p "${FAKE_HOME}/kube-store" "${FAKE_HOME}/Working/Enterprise/linked"
  printf 'FAKE-LINKED\n' > "${FAKE_HOME}/kube-store/config"
  ln -sfn "${FAKE_HOME}/kube-store" "${FAKE_HOME}/Working/Enterprise/linked/.kube"
  one 'cat config' "$(jq -nc --arg c "${FAKE_HOME}/kube-store" '{cwd: $c}')"
  rm "${FAKE_HOME}/Working/Enterprise/linked/.kube"
  [ "$(field .invoked)" = "null" ]
  [[ "$(field .error)" == *"is protected"* ]]
}

@test "a working directory whose name is a pattern asks" {
  need_sandbox
  local name
  local -a dirs=()
  for name in 'a{b' 'a}b' 'a{b,c}' 'a\b' 'a[b]' 'a*' 'a?'; do
    mkdir -p "${FAKE_HOME}/names/${name}"
    printf 'FAKE-NAME\n' > "${FAKE_HOME}/names/${name}/.env"
    dirs+=("${FAKE_HOME}/names/${name}")
  done
  drive "$(jq -nc '[$ARGS.positional[] | {cwd: ., params: {command: "cat .env"}}]' --args "${dirs[@]}")"
  [ "$(field .approval | sort | uniq -c | tr -s ' ')" = " 7 exec" ]
}

@test "a linked .git or .omp asks, as the link itself could be replaced" {
  need_sandbox
  local dir="${FAKE_HOME}/links"
  mkdir -p "${dir}/git" "${dir}/omp" "${dir}/store"
  touch "${dir}/store/x"
  ln -sfn "${dir}/store" "${dir}/git/.git"
  ln -sfn "${dir}/store" "${dir}/omp/.omp"
  drive "$(jq -nc --arg d "${dir}" '["git", "omp"] | map({cwd: "\($d)/\(.)", params: {command: "ls"}})')"
  [ "$(field .approval)" = $'exec\nexec' ]
}

@test "one command ending does not lift the protection of another" {
  need_sandbox
  local dir="${FAKE_HOME}/turns" name
  for name in .omp .git; do
    mkdir -p "${dir}${name}"
    # The first one makes the placeholder and removes it when it ends.
    drive "$(jq -nc --arg d "${dir}${name}" --arg n "${name}" '[{parallel: [
      {cwd: $d, params: {command: "sleep 2"}, run: true},
      {cwd: $d, params: {command: "sleep 3; mkdir \($n) && echo LIFTED"}, run: true, delay: 1000}]}]')"
    [ "$(field .approval)" = $'write\nwrite' ]
    [ "$(field '.result.stdout | select(. != "")')" = "" ]
    [ "$(jq -s '.[1].result.exit' "${BASE}/out.jsonl")" != "0" ]
  done
}

@test "a command in the background keeps its turn until it ends" {
  linux_only "commands take turns on Linux only: srt leaves no placeholders on macOS"
  need_sandbox
  local dir="${FAKE_HOME}/background"
  mkdir -p "${dir}"
  drive "$(jq -nc --arg d "${dir}" '[
    {cwd: $d, params: {command: "sleep 3"}, run: true, background: true},
    {cwd: $d, params: {command: "sleep 3; mkdir .omp && echo LIFTED"}, run: true}]')"
  [ "$(jq -s '.[0].result.background' "${BASE}/out.jsonl")" = "true" ]
  [ "$(jq -s '.[1].result.stdout' "${BASE}/out.jsonl")" = '""' ]
  [ "$(jq -s '.[1].ms > 5000' "${BASE}/out.jsonl")" = "true" ]
}

@test "a stopped, failed or cancelled command gives its turn back" {
  linux_only "commands take turns on Linux only: srt leaves no placeholders on macOS"
  need_sandbox
  local dir="${FAKE_HOME}/release"
  mkdir -p "${dir}"
  # Each of these leaves early; the last one still runs.
  drive "$(jq -nc --arg d "${dir}" '[{parallel: ([
      {params: {command: "sleep 30"}, killAfter: 3000},
      {params: {command: "echo never"}, failToStart: true, delay: 200},
      {params: {command: "echo waiting"}, abortAfter: 300, delay: 400},
      {params: {command: "echo last"}, delay: 600}] | map(. + {cwd: $d, run: true}))}]')"
  [ "$(jq -s -r '.[1].error' "${BASE}/out.jsonl")" = "Error: not started" ]
  [ "$(jq -s '.[2].invoked' "${BASE}/out.jsonl")" = "null" ]
  [ "$(jq -s '.[2].ms < 2500' "${BASE}/out.jsonl")" = "true" ]
  [ "$(jq -s -r '.[3].result.stdout' "${BASE}/out.jsonl")" = "last" ]
  [ "$(jq -s '.[3].ms < 15000' "${BASE}/out.jsonl")" = "true" ]
}

@test "a command that waits too long for its turn says why" {
  linux_only "commands take turns on Linux only: srt leaves no placeholders on macOS"
  need_sandbox
  local dir="${FAKE_HOME}/waiting"
  mkdir -p "${dir}"
  sed 's/^const TURN_WAIT_MS = .*/const TURN_WAIT_MS = 500;/' "${EXT}" > "${BASE}/short-wait.ts"
  drive "$(jq -nc --arg d "${dir}" '[{parallel: [
    {cwd: $d, params: {command: "sleep 3"}, run: true},
    {cwd: $d, params: {command: "echo late"}, run: true, delay: 300}]}]')" "${BASE}/short-wait.ts"
  [ "$(jq -s '.[1].invoked' "${BASE}/out.jsonl")" = "null" ]
  [[ "$(jq -s -r '.[1].error' "${BASE}/out.jsonl")" == *"another command"* ]]
}

@test "srt's own protected files stay so in a directory that has both .omp and .git, too" {
  need_sandbox
  # srt puts placeholders for more files than these, and removes them as well.
  local dir="${FAKE_HOME}/both"
  mkdir -p "${dir}/.omp"
  touch "${dir}/.omp/config.yml"
  command git init -q "${dir}"
  drive "$(jq -nc --arg d "${dir}" '[{parallel: [
    {cwd: $d, params: {command: "sleep 2"}, run: true},
    {cwd: $d, params: {command: "sleep 3; mkdir .claude && echo LIFTED; echo x > .mcp.json && echo LIFTED"},
      run: true, delay: 1000}]}]')"
  [ "$(field .approval)" = $'write\nwrite' ]
  [ "$(field '.result.stdout | select(. != "")')" = "" ]
}

@test "commands in different directories run side by side" {
  need_sandbox
  mkdir -p "${FAKE_HOME}/left" "${FAKE_HOME}/right"
  drive "$(jq -nc --arg h "${FAKE_HOME}" '[{parallel: ["left", "right"]
    | map({cwd: "\($h)/\(.)", params: {command: "sleep 3; echo \(.)"}, run: true})}]')"
  [ "$(field .result.exit)" = $'0\n0' ]
  [ "$(jq -s '[.[].ms] | max < 5500' "${BASE}/out.jsonl")" = "true" ]
}

@test "waiting for a command in the background looks at /proc about once a second" {
  linux_only "there is no /proc on macOS"
  need_sandbox
  local dir="${FAKE_HOME}/polls" looks
  mkdir -p "${dir}"
  sed "s#^function isRunning(.*#&\n  require(\"node:fs\").appendFileSync(\"${BASE}/looks\", \"x\");#" \
    "${EXT}" > "${BASE}/counted.ts"
  drive "$(jq -nc --arg d "${dir}" '[
    {cwd: $d, params: {command: "sleep 4"}, run: true, background: true},
    {cwd: $d, params: {command: "true"}, run: true}]')" "${BASE}/counted.ts"
  looks="$(wc -c < "${BASE}/looks")"
  echo "looks: ${looks}"
  ((looks >= 3 && looks <= 9))
}

@test "a call keeps its own working directory while another one starts" {
  need_sandbox
  mkdir -p "${FAKE_HOME}/other"
  drive "$(jq -nc --arg p "${PROJECT}" --arg o "${FAKE_HOME}/other" '[{parallel: [
    {cwd: $p, params: {command: "true"}, run: true}, {cwd: $o, params: {command: "true "}, run: true}]}]')"
  [ "$(field '.config.filesystem.allowWrite[0] | .path? // .')" = "${PROJECT}"$'\n'"${FAKE_HOME}/other" ]
}

@test "the search for secrets recovers from a failure and sees new worktrees" {
  need_sandbox
  local fd real_fd worktree="${BASE}/tree/.worktrees/new/secrets"
  fd="${BASE}/flaky-fd"
  real_fd="$(command -v fd)"
  printf '#!/bin/sh\n[ ! -e "%s" ] || exit 1\nexec "%s" "$@"\n' "${BASE}/fd-broken" "${real_fd}" > "${fd}"
  chmod +x "${fd}"
  touch "${BASE}/fd-broken"
  # The delay lets every search of the first command end, not only the first.
  sed "s#^const FD = .*#const FD = \"${fd}\";#" "${EXT}" > "${BASE}/flaky.ts"
  drive "$(jq -nc --arg b "${BASE}/fd-broken" --arg w "${worktree}" '[
    {params: {command: "echo one"}, run: true},
    {params: {command: "echo two"}, run: true, setup: "rm \($b)", delay: 1000},
    {params: {command: "cat \($w)/x"}, run: true, setup: "mkdir -p \($w); echo FAKE-WORKTREE > \($w)/x"}]')" \
    "${BASE}/flaky.ts"
  [[ "$(jq -s -r '.[0].error' "${BASE}/out.jsonl")" == *"cannot look up"* ]]
  [ "$(jq -s -r '.[1].result.stdout' "${BASE}/out.jsonl")" = "two" ]
  [ "$(jq -s -r '.[2].result.stdout' "${BASE}/out.jsonl")" = "" ]
}

@test "stopping a call stops the search for secrets" {
  need_sandbox
  local fd="${BASE}/slow-fd"
  printf '#!/bin/sh\nexec sleep 20\n' > "${fd}"
  chmod +x "${fd}"
  sed "s#^const FD = .*#const FD = \"${fd}\";#" "${EXT}" > "${BASE}/slow.ts"
  one 'echo hi' '{"abortAfter":500}' "${BASE}/slow.ts"
  [ "$(field .invoked)" = "null" ]
  [ "$(field '.ms < 10000')" = "true" ]
}

@test "stopping a call does not wait for the search below the home, which goes on" {
  need_sandbox
  local fd="${BASE}/home-slow-fd"
  # Slow once, and only for the patterns that are looked up once per session.
  # shellcheck disable=SC2016 # expands in the stub
  printf '#!/bin/sh\ncase "$*" in *Working/Enterprise*) echo x >> "%s"; sleep 6 ;; esac\nexec "%s" "$@"\n' \
    "${BASE}/home-searches" "$(command -v fd)" > "${fd}"
  chmod +x "${fd}"
  sed "s#^const FD = .*#const FD = \"${fd}\";#" "${EXT}" > "${BASE}/home-slow.ts"
  drive "$(jq -nc --arg h "${FAKE_HOME}" '[
    {params: {command: "echo never"}, run: true, abortAfter: 1000},
    {params: {command: "cat \($h)/Working/Enterprise/x/.kube/config; echo after"}, run: true}]')" \
    "${BASE}/home-slow.ts"
  [ "$(jq -s '.[0].invoked' "${BASE}/out.jsonl")" = "null" ]
  [ "$(jq -s '.[0].ms < 4000' "${BASE}/out.jsonl")" = "true" ]
  [ "$(jq -s -r '.[1].result.stdout' "${BASE}/out.jsonl")" = "after" ]
  # Two patterns, searched for once: the second call waited for the first one's.
  [ "$(wc -l < "${BASE}/home-searches")" -eq 2 ]
}

@test "in a subagent, what cannot be sandboxed runs outside without a question" {
  need_sandbox
  # Not wanted, but how omp treats a tier without a policy there: see the header.
  local repo="${FAKE_HOME}/subagent"
  command git init -q "${repo}"
  drive "$(jq -nc --arg r "${repo}" '["\($r)/.git", $r]
    | map({cwd: ., params: {command: "ls | head"}, query: {prompts: false}, run: true})')"
  [ "$(field .approval)" = $'exec\nwrite' ]
  [ "$(jq -s -r '.[0].invoked.command' "${BASE}/out.jsonl")" = "ls | head" ]
  sed 's/sandbox-runtime/not-installed/g' "${EXT}" > "${BASE}/no-srt.ts"
  one 'ls | head' '{"query": {"prompts": false}}' "${BASE}/no-srt.ts"
  [ "$(field .approval)" = "exec" ]
  [ "$(field .invoked.command)" = "ls | head" ]
  # A rule that asks still has its policy, which omp refuses there.
  drive "$(jq -nc --arg r "${repo}" '[{cwd: "\($r)/.git", params: {command: "ls && git push"},
    query: {prompts: false}}]')"
  [ "$(field .approval.policy)" = "prompt" ]
}

@test "the intent omp asks the model for is not an unknown input" {
  need_sandbox
  # omp takes it off, but not with tools.intentTracing off, as in print mode.
  one 'ls | head' '{"params": {"i": "list the files"}}'
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.exit)" = "0" ]
}

@test "protected folders inside the working directory stay hidden and unwritable" {
  need_sandbox
  # A read rule below the cwd, one below a folder that is read-only, and
  # folders that both lists hold.
  local dir="${FAKE_HOME}/.config"
  mkdir -p "${dir}/rclone" "${dir}/sops/age" "${dir}/.omp"
  printf 'FAKE-CONFIG\n' | tee "${dir}/rclone/rclone.conf" "${dir}/sops/age/keys.txt" "${dir}/.omp/.env" > /dev/null
  printf 'plain\n' > "${dir}/.omp/config.yml"
  drive "$(jq -nc --arg d "${dir}" '[
    "cat rclone/rclone.conf sops/age/keys.txt .omp/.env", "cat .omp/config.yml", "echo x > .omp/config.yml",
    "echo x > rclone/rclone.conf", "mv rclone moved", "mv .omp moved"
    | {cwd: $d, params: {command: .}, run: true}]')"
  run cat "${BASE}/out.jsonl"
  [[ "${output}" != *FAKE-CONFIG* ]]
  [ "$(field '.result.stdout | select(. != "")')" = "plain" ]
  # On Linux the write to rclone lands in the empty folder that hides it, and is lost.
  local wrote=false
  [[ "${OS}" != Linux ]] || wrote=true
  [ "$(field '.result.exit == 0')" = $'false\ntrue\nfalse\n'"${wrote}"$'\nfalse\nfalse' ]
  [ "$(cat "${dir}/rclone/rclone.conf" "${dir}/.omp/config.yml")" = $'FAKE-CONFIG\nplain' ]
}

@test "no writable path lies in a hidden one, which would show it again" {
  need_sandbox
  one 'true'
  # srt mounts the writable paths back over the hidden folder that holds them.
  jq -e '.config.filesystem | [.denyRead[] | .path? // .] as $hidden
    | [.allowWrite[] | .path? // .] | length > 2 and all(. as $w | $hidden
      | all(. as $h | $w != $h and ($w | startswith($h + "/") | not)))' "${BASE}/out.jsonl"
}

@test "a deny rule wins over unsandboxed, and an unknown input asks" {
  drive '[
    {"params":{"command":"age -d x","unsandboxed":true}},
    {"params":{"command":"ls","env":{"A":"b"}}},
    {"params":{"command":"git status","cwd":"/"}},
    {"params":{"command":"age -d x","cwd":"/"}}
  ]'
  [ "$(field .approval.policy)" = $'deny\nprompt\nprompt\ndeny' ]
}

@test "a call without a recorded approval is judged again" {
  need_sandbox
  drive "$(jq -nc --arg s "${FAKE_HOME}/.ssh" '[
    {params: {command: "echo hi"}, run: true, noApproval: true},
    {params: {command: "ls"}, cwd: $s, run: true, noApproval: true}]')"
  [[ "$(jq -s -r '.[0].invoked.command' "${BASE}/out.jsonl")" == *"/dist/cli.js"* ]]
  [ "$(jq -s '.[1].invoked' "${BASE}/out.jsonl")" = "null" ]
}

@test "macOS: a keychain cannot be read, and only because its directory is hidden" {
  macos_only
  need_sandbox
  local keychain="${FAKE_HOME}/Library/Keychains/fake.keychain-db" searched
  local read_item="security find-generic-password -s fake-item -w '${keychain}'"
  mkdir -p "${FAKE_HOME}/Library/Keychains"
  searched="$(security list-keychains)"
  security create-keychain -p fake "${keychain}"
  security add-generic-password -A -a fake -s fake-item -w FAKE-ITEM "${keychain}"
  one "${read_item}"
  cp "${BASE}/out.jsonl" "${BASE}/hidden.jsonl"
  sed 's#"~/Library/Keychains",##' "${EXT}" > "${BASE}/mutant-keychain.ts"
  one "${read_item}" '{}' "${BASE}/mutant-keychain.ts"
  security delete-keychain "${keychain}"
  [ "$(security list-keychains)" = "${searched}" ]
  [ "$(field .result.stdout)" = "FAKE-ITEM" ]
  [ "$(jq -r .approval "${BASE}/hidden.jsonl")" = "write" ]
  [ "$(jq -r .result.stdout "${BASE}/hidden.jsonl")" = "" ]
}

@test "macOS: .omp and .git cannot be planted under another case" {
  macos_only
  need_sandbox
  local dir="${FAKE_HOME}/cases"
  mkdir -p "${dir}"
  drive "$(jq -nc --arg d "${dir}" '["mkdir .OMP", "mkdir a && mv a .Omp", "mkdir .GIT", "mkdir b && mv b .Git",
    "ln -s /tmp .oMp"] | map({cwd: $d, params: {command: .}, run: true})')"
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.exit == 0' | sort -u)" = "false" ]
  [ ! -e "${dir}/.omp" ]
  [ ! -e "${dir}/.git" ]
}

@test "macOS: a hard link reaches neither a hidden file nor one outside" {
  macos_only
  need_sandbox
  printf 'before\n' > "${FAKE_HOME}/outside/linked"
  drive "$(jq -nc --arg h "${FAKE_HOME}" '[
    "ln \($h)/.ssh/id_fake hard-read; cat hard-read", "ln sub/.env hard-env; cat hard-env",
    "ln \($h)/outside/linked hard-write; echo after > hard-write"
    | {params: {command: .}, run: true}]')"
  run cat "${BASE}/out.jsonl"
  [[ "${output}" != *FAKE-* ]]
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(cat "${FAKE_HOME}/outside/linked")" = "before" ]
}

@test "macOS: a hidden file cannot be overwritten, removed or moved, nor its directory" {
  macos_only
  need_sandbox
  drive "$(jq -nc '["echo x > sub/.env", "echo x >> sub/.env", "rm -f sub/.env", "mv sub/.env moved", "mv sub moved"
    | {params: {command: .}, run: true}]')"
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.exit == 0' | sort -u)" = "false" ]
  [ "$(cat "${PROJECT}/sub/.env")" = "FAKE-ENV" ]
}

@test "macOS: a port of this machine cannot be reached" {
  macos_only
  need_sandbox
  command -v python3 > /dev/null || skip "python3 is not installed"
  local pid port="" i
  python3 -c 'import socket, sys, time
s = socket.create_server(("127.0.0.1", 0)); open(sys.argv[1], "w").write(str(s.getsockname()[1])); time.sleep(60)' \
    "${BASE}/port" 3>&- &
  pid=$!
  for ((i = 0; i < 100; i++)); do
    [[ ! -s "${BASE}/port" ]] || break
    sleep 0.1
  done
  port="$(< "${BASE}/port")"
  python3 -c "import socket; socket.create_connection(('127.0.0.1', ${port}))"
  one "python3 -c 'import socket; socket.create_connection((\"127.0.0.1\", ${port})); print(\"CONNECTED\")'"
  kill "${pid}"
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.stdout)" = "" ]
  [[ "$(field .result.stderr)" == *"not permitted"* ]]
}

@test "macOS: below the top of a repository git works, and its .git stays closed" {
  macos_only
  need_sandbox
  local repo="${FAKE_HOME}/below"
  mkdir -p "${repo}/deep"
  command git init -q "${repo}"
  drive "$(jq -nc --arg d "${repo}/deep" '["git rev-parse --show-prefix | cat", "touch ../.git/hooks/pre-commit",
    "mkdir .git", "touch ../planted"] | map({cwd: $d, params: {command: .}, run: true})')"
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.exit == 0')" = $'true\nfalse\nfalse\nfalse' ]
  [ "$(jq -s -r '.[0].result.stdout' "${BASE}/out.jsonl")" = "deep/" ]
}

@test "macOS: a protected working directory is known under another case" {
  macos_only
  need_sandbox
  mkdir -p "${FAKE_HOME}/.config/rclone" "${FAKE_HOME}/Working/Enterprise/cwd/.KUBE" "${FAKE_HOME}/upper/Secrets/Data"
  drive "$(jq -nc --arg h "${FAKE_HOME}" '["\($h)/.CONFIG/RCLONE", "\($h)/.SSH", "\($h)/.SSH/new",
    "\($h)/Working/Enterprise/cwd/.KUBE", "\($h)/upper/Secrets/Data", "/srv/x/.GIT"]
    | map({cwd: ., params: {command: "ls"}})')"
  [ "$(field .approval | sort | uniq -c | tr -s ' ')" = " 6 exec" ]
  [ "$(field .status | rg -c 'is protected|inside a git directory')" = "6" ]
}

@test "macOS: secrets under another case are hidden, and those of the repository above" {
  macos_only
  need_sandbox
  local repo="${FAKE_HOME}/above" kube="${FAKE_HOME}/Working/Enterprise/upper/.KUBE"
  mkdir -p "${repo}/deep/sub" "${repo}/Secrets/DATA" "${repo}/other" "${kube}"
  command git init -q "${repo}"
  printf 'FAKE-CASE\n' | tee "${repo}/deep/sub/.ENV" "${repo}/deep/TOP.AGE" "${repo}/deep/.Env.Local" \
    "${kube}/config" "${repo}/.env" "${repo}/top.age" "${repo}/Secrets/DATA/x.yaml" "${repo}/other/.envrc" > /dev/null
  printf 'plain\n' > "${repo}/readme.txt"
  drive "$(jq -nc --arg d "${repo}/deep" --arg k "${kube}" '["cat sub/.ENV", "cat TOP.AGE", "cat .Env.Local",
    "cat \($k)/config", "cat ../.env", "cat ../top.age", "cat ../Secrets/DATA/x.yaml", "cat ../other/.envrc",
    "cat ../readme.txt" | {cwd: $d, params: {command: .}, run: true}]')"
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.stdout | select(. != "")')" = "plain" ]
}

# What the extension would stop for ${STATE}/settings/7.json, asked of a copy that
# notes a signal instead of sending it. Args: pids from before the launch, and
# `stop` to go through with it.
selects() {
  local out="${BASE}/selected.json"
  sed 's/process\.kill(pid, "SIGKILL")/signals.push(pid)/' "${EXT}" > "${BASE}/select-ext.ts"
  printf '\nconst signals: number[] = [];\nexport { sandboxed, stopLeftovers, isRunning, signals };\n' \
    >> "${BASE}/select-ext.ts"
  if grep -F 'process.kill' "${BASE}/select-ext.ts"; then
    return 1
  fi
  jq -nc --arg settings "${STATE}/settings/7.json" --argjson older "[${1:-}]" --arg stop "${2:-}" \
    '{$settings, $older, $stop}' > "${BASE}/select.json"
  cat > "${BASE}/select.ts" << 'EOF'
import { readFileSync, writeFileSync } from "node:fs";
const base = process.env.OMP_SANDBOX_BASE;
const attempt = (fn) => {
  try {
    return fn();
  } catch (error) {
    return String(error);
  }
};
// omp lets no extension exit while it loads, and would call a model.
export default (pi) => pi.on("session_start", async () => {
  const ext = await import(process.env.OMP_SANDBOX_EXT).catch((error) => ({ failed: String(error) }));
  const { settings, older, stop } = JSON.parse(readFileSync(`${base}/select.json`, "utf8"));
  const pids = new Set(older);
  const picked = attempt(() => ext.sandboxed(settings, pids));
  if (stop) attempt(() => ext.stopLeftovers(settings, pids));
  const running = attempt(() => ext.isRunning(settings, pids));
  writeFileSync(`${base}/selected.json`, JSON.stringify({ picked, running, signals: ext.signals?.length }));
  process.exit(0);
});
EOF
  rm -f "${out}"
  (
    cd "${PROJECT}" || exit 1
    env HOME="${FAKE_HOME}" OMP_SANDBOX_BASE="${BASE}" OMP_SANDBOX_EXT="${BASE}/select-ext.ts" \
      timeout 60 omp -p --no-session --no-extensions --config "${BASE}/config.yml" \
      -e "${BASE}/select.ts" "unused" > "${BASE}/omp.log" 2>&1 < /dev/null
  ) || true
  cat "${out}"
}

# A process in a sandbox with these rules; sets JAILED to its pid.
jail() {
  /usr/bin/sandbox-exec -p "(version 1)(allow default)$1" /bin/sleep 60.8 3>&- &
  JAILED=$!
}

# The settings of a command, and a process in its sandbox: sets STATE and MEMBER.
jailed_command() {
  STATE="${BASE}/state-${BATS_TEST_NUMBER}"
  mkdir -p "${STATE}/settings"
  echo '{}' | tee "${STATE}/settings/0.json" > "${STATE}/settings/7.json"
  jail "(deny file-read* (literal \"${STATE}/settings/7.json\"))"
  MEMBER="${JAILED}"
}

@test "macOS: a repository that holds the home is not searched for every command" {
  macos_only
  need_sandbox
  mkdir -p "${FAKE_HOME}/dotted/sub" "${FAKE_HOME}/dotless" "${FAKE_HOME}/.git/refs"
  printf 'FAKE-DOT\n' | tee "${FAKE_HOME}/dotted/sub/.env" > "${FAKE_HOME}/dotless/.env"
  drive "$(jq -nc --arg d "${FAKE_HOME}/dotted" '[{cwd: $d, params: {command: "true"}, run: true}]')"
  rm -r "${FAKE_HOME}/.git"
  [ "$(field .result.exit)" = "0" ]
  field '.config.filesystem.denyRead[].path' > "${BASE}/hidden"
  grep -xF "${FAKE_HOME}/dotted/sub/.env" "${BASE}/hidden"
  grep -xF "${FAKE_HOME}/Working/Enterprise/x/.kube" "${BASE}/hidden"
  # A known limit.
  run grep -F "${FAKE_HOME}/dotless" "${BASE}/hidden"
  [ "${status}" -eq 1 ]
}

@test "macOS: a failure to stop what is left does not hide the result" {
  macos_only
  need_sandbox
  # 1.json is that of the first start, which has to work.
  sed 's|^  for (let round = 0;|  if (!settings.endsWith("/1.json")) throw new Error("made up");\n&|' \
    "${EXT}" > "${BASE}/no-stop.ts"
  one 'echo done' '{}' "${BASE}/no-stop.ts"
  [ "$(field .error)" = "null" ]
  [ "$(field .result.stdout)" = "done" ]
  [ "$(field .notified)" = "Error: made up" ]
}

@test "macOS: nothing is stopped once the settings of a command are gone" {
  macos_only
  need_sandbox
  local file pid
  jailed_command
  sleep 1
  selects "" | jq -e --argjson m "${MEMBER}" '. == {picked: [$m], running: false, signals: 0}'
  bash -c 'sleep 60.8; :' "${STATE}/settings/7.json" 3>&- &
  pid=$!
  for file in 7 0; do
    mv "${STATE}/settings/${file}.json" "${STATE}/settings/away"
    # Whoever names the settings still counts as running.
    selects "" stop | jq -e '(.picked | type) == "string" and .signals == 0 and .running == true'
    mv "${STATE}/settings/away" "${STATE}/settings/${file}.json"
  done
  kill "${pid}" "${MEMBER}"
}

@test "macOS: a process in the sandbox of another program is not picked" {
  macos_only
  need_sandbox
  local -a others=()
  jailed_command
  jail "(deny file-read* (subpath \"${STATE}\"))"
  others+=("${JAILED}")
  # Directories, but no files.
  jail "(deny file-read-data (subpath \"${STATE}\"))(allow file-read-data (vnode-type DIRECTORY))"
  others+=("${JAILED}")
  jail "(deny file-read* (subpath \"${STATE}\"))(allow file-read* (literal \"${STATE}/settings\"))"
  others+=("${JAILED}")
  sleep 60.8 3>&- &
  others+=("$!")
  sleep 1
  kill -0 "${others[@]}"
  selects | jq -e --argjson m "${MEMBER}" '.picked == [$m]'
  kill "${others[@]}" "${MEMBER}"
}

@test "macOS: a process from before the launch is not picked" {
  macos_only
  need_sandbox
  jailed_command
  sleep 1
  selects "${MEMBER}" | jq -e '.picked == []'
  kill "${MEMBER}"
}

@test "macOS: a directory with a .git can be moved in, one with a secret cannot be moved out" {
  macos_only
  need_sandbox
  local dir="${FAKE_HOME}/moves"
  mkdir -p "${dir}/dep/.git" "${dir}/hidden/deep"
  printf 'FAKE-MOVE\n' > "${dir}/hidden/deep/.env"
  # The first two are known limits: Seatbelt sees only the name of what is moved.
  # shellcheck disable=SC2016 # expands in the sandbox
  drive "$(jq -nc --arg d "${dir}" '["mkdir -p $TMPDIR/r/.git $TMPDIR/r/.vscode && echo {} > $TMPDIR/r/.mcp.json
      mv $TMPDIR/r in",
    "mv dep $TMPDIR/dep && echo x > $TMPDIR/dep/.git/commondir && mv $TMPDIR/dep dep",
    "mkdir .vscode", "mkdir -p x/y/.vscode; echo {} > x/y/.vscode/tasks.json", "echo {} > hidden/.mcp.json",
    "mv hidden $TMPDIR/out", "mv hidden/deep $TMPDIR/out", "cat $TMPDIR/out/deep/.env $TMPDIR/out/.env"]
    | map({cwd: $d, params: {command: .}, run: true})')"
  [ "$(field '.result.exit == 0' | tr '\n' ' ')" = "true true false false false false false false " ]
  [ -d "${dir}/in/.git" ]
  [ -d "${dir}/in/.vscode" ]
  [ -f "${dir}/in/.mcp.json" ]
  [ -f "${dir}/dep/.git/commondir" ]
  run grep -r FAKE-MOVE "${BASE}/out.jsonl"
  [ "${status}" -eq 1 ]
}

@test "macOS: what a command leaves running is stopped when it ends, and nothing else" {
  macos_only
  need_sandbox
  # They end by themselves when the test fails.
  local tag="60.6${RANDOM}" rules
  local -a others=()
  mkdir -p "${FAKE_HOME}/leaves" "${FAKE_HOME}/stays"
  sleep "${tag}9" 3>&- &
  others+=("$!")
  # Programs in a sandbox of their own that start while the command runs: one
  # that may read no file here, and one that may still read directories.
  for rules in "" "(allow file-read-data (vnode-type DIRECTORY))"; do
    (
      until [[ -e "${FAKE_HOME}/leaves/started" ]]; do sleep 0.1; done
      exec /usr/bin/sandbox-exec -p "(version 1)(allow default)
        (deny file-read-data (subpath \"$(realpath "${TMPDIR:-/tmp}")\"))${rules}" /bin/sleep "${tag}8"
    ) 3>&- &
    others+=("$!")
  done
  # The second command is still running when the first one ends.
  drive "$(jq -nc --arg h "${FAKE_HOME}" --arg t "${tag}" '[{parallel: [
    {cwd: "\($h)/leaves", run: true, params: {command: "exec 2> /dev/null; sleep \($t)1 > /dev/null &
      nohup sleep \($t)2 > /dev/null & (env -i /bin/sleep \($t)3 > /dev/null &)
      perl -MPOSIX -e \"fork and exit; setsid; exec qw(/usr/bin/env -i /bin/sleep \($t)4)\" > /dev/null
      sh -c \"sleep \($t)6; :\" ${TMPDIR%/tmp}/settings/*.json > /dev/null &
      touch started; sleep 2; echo started"}},
    {cwd: "\($h)/stays", run: true, params: {command: "sleep \($t)5 > /dev/null 2>&1 & p=$!
      sleep 6; kill -0 $p && echo alive"}}]},
    {params: {command: "echo last"}, run: true, setup: "pgrep -f \"sleep \($t)[1-6]\" > still-there"}]')"
  [ "$(field '.result.stdout | rtrimstr("\n")')" = $'started\nalive\nlast' ]
  [ ! -s "${PROJECT}/still-there" ]
  [ "$(jq -s '.[0].ms < 5500' "${BASE}/out.jsonl")" = "true" ]
  [ "$(pgrep -f "^(/bin/)?sleep ${tag/./\\.}[89]" | wc -l)" -eq 3 ]
  kill "${others[@]}"
  run pgrep -f "sleep ${tag/./\\.}[1-6]"
  [ "${output}" = "" ]
}

@test "macOS: a killed command, one in the background and the end of omp leave nothing running" {
  macos_only
  need_sandbox
  local tag="60.7${RANDOM}"
  drive "$(jq -nc --arg t "${tag}" '[
    {params: {command: "exec > /dev/null 2>&1; sleep \($t)1"}, run: true, killAfter: 2500, killSignal: "SIGKILL"},
    {params: {command: "sleep 2; touch went-on; sleep \($t)2 > /dev/null 2>&1 &
      wait $!; true"}, run: true, background: true},
    {params: {command: "touch second; sleep 3; sleep \($t)3 > /dev/null 2>&1 & sleep 3; touch ended"},
      run: true, background: true},
    {params: {command: "sleep 7"}, run: true},
    {params: {command: "true"}, run: true, setup: "pgrep -xf \"sleep \($t)3\" > still-there"}]')"
  [ -e "${PROJECT}/went-on" ]
  [ -e "${PROJECT}/ended" ]
  [ ! -s "${PROJECT}/still-there" ]
  run pgrep -f "sleep ${tag/./\\.}[1-3]"
  [ "${output}" = "" ]
}

@test "macOS: a program planted on PATH does not run outside the sandbox" {
  macos_only
  need_sandbox
  local plant="${PROJECT}/plant" name
  mkdir -p "${plant}"
  for name in env which sh bash; do
    printf '#!/bin/sh\necho %s >> "%s/outside/planted"\nexec "%s" "$@"\n' "${name}" "${FAKE_HOME}" \
      "$(PATH=/usr/bin:/bin type -P "${name}")" > "${plant}/${name}"
    chmod +x "${plant}/${name}"
  done
  # shellcheck disable=SC2016 # expands in the sandbox
  one 'printf "%s" "${PATH}"' "$(jq -nc --arg p "plant:${plant}:${PATH}" '{env: {PATH: $p}}')"
  run cat "${FAKE_HOME}/outside/planted"
  echo "ran outside: ${output}"
  [ "${status}" -ne 0 ]
  [ "$(field .result.stdout)" = "plant:${plant}:${PATH}" ]
}

@test "macOS: a hidden link does not leave its target writable, nor another case of the name" {
  macos_only
  need_sandbox
  local dir="${FAKE_HOME}/targets" name
  mkdir -p "${dir}/cfg" "${dir}/link"
  printf 'FAKE-TARGET\n' > "${dir}/cfg/prod"
  ln -s ../cfg/prod "${dir}/link/.env"
  # srt puts four or more paths of one shape into one rule.
  for name in a b c d e; do
    mkdir -p "${dir}/${name}"
    printf 'FAKE-GROUP\n' > "${dir}/${name}/.env"
  done
  drive "$(jq -nc --arg d "${dir}" '["echo x > cfg/prod", "echo x > link/.env", "echo x > a/.ENV", "rm -f b/.ENV",
    "mv c/.Env c/x"] | map({cwd: $d, params: {command: .}, run: true})')"
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.exit == 0' | sort -u)" = "false" ]
  [ "$(cat "${dir}"/cfg/prod "${dir}"/[a-e]/.env | sort | uniq -c | tr -s ' ')" = $' 5 FAKE-GROUP\n 1 FAKE-TARGET' ]
  # srt itself makes this one writable, by both names.
  jq -s -e '.[0].config.filesystem.denyWrite | map(.path? // .)
    | index("/tmp/claude") and index("/private/tmp/claude")' "${BASE}/out.jsonl"
}

@test "macOS: a .git below the working directory cannot be planted, moved or changed" {
  macos_only
  need_sandbox
  local dir="${FAKE_HOME}/nested"
  mkdir -p "${dir}/dep/.git/hooks" "${dir}/a" "${dir}/b/c/d/e/f"
  drive "$(jq -nc --arg d "${dir}" '["mkdir a/.git", "mkdir a/.GIT", "mkdir -p new/deep/.git", "echo x > a/.git",
    "mkdir a/p && mv a/p a/.git", "ln -s /tmp b/.git", "ln -s /tmp b/c/d/e/f/.Git", "mv dep/.git dep/moved",
    "echo x > dep/.git/commondir", "echo x > dep/.git/hooks/post-checkout", "mkdir a/git"]
    | map({cwd: $d, params: {command: .}, run: true})')"
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.exit == 0' | sort | uniq -c | tr -s ' ')" = $' 10 false\n 1 true' ]
  [ -z "$(fd --unrestricted --ignore-case --glob .git "${dir}/a" "${dir}/b" "${dir}/new")" ]
}

@test "macOS: a sandbox that does not start leaves the built-in approval" {
  macos_only
  sed "s#\"/usr/bin/sandbox-exec\"#\"/nonexistent\"#" "${EXT}" > "${BASE}/no-exec.ts"
  sed 's/network: {/network: 1, x: {/' "${EXT}" > "${BASE}/bad-config.ts"
  local mutant
  for mutant in no-exec bad-config; do
    run cmp -s "${EXT}" "${BASE}/${mutant}.ts"
    [ "${status}" -ne 0 ]
    one 'ls' '{}' "${BASE}/${mutant}.ts"
    [ "$(field .approval)" = "exec" ]
    [ "$(field .invoked.command)" = "ls" ]
    [[ "$(field .status)" == *"not sandboxed"* ]]
  done
}

@test "macOS: commands in one directory run side by side" {
  macos_only
  need_sandbox
  drive "$(jq -nc '[{parallel: ["one", "two"] | map({params: {command: "sleep 3; echo \(.)"}, run: true})}]')"
  [ "$(field '.result.stdout | rtrimstr("\n")')" = $'one\ntwo' ]
  [ "$(jq -s '[.[].ms] | max < 5500' "${BASE}/out.jsonl")" = "true" ]
}

@test "config keeps the write approval mode the sandbox relies on" {
  [ "$(yq -r '.tools.approvalMode' "${BASE}/config.yml")" = "write" ]
}
