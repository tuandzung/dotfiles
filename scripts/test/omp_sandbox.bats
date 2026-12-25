#!/usr/bin/env bats
# @file omp_sandbox.bats
# @brief Tests for oh-my-pi's bash sandbox, home/private_dot_omp/agent/extensions/sandbox.ts.tmpl
# @description
#   Renders the extension for a fake home and loads it into the real omp binary
#   next to a harness that drives the tool it registers, so every decision goes
#   through omp's own approval code and the rendered bash.patterns. No model is
#   called: the harness exits omp at session_start. Secrets are fakes.
#
#   The tests that start a real sandbox need bwrap, socat and sandbox-runtime.
#   They look for its package where npm installs it for mise's node, or in
#   OMP_SANDBOX_TEST_SRT, and skip where a sandbox cannot start.

bats_require_minimum_version 1.5.0

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  local tool
  for tool in chezmoi yq jq omp node; do
    command -v "${tool}" > /dev/null || skip "${tool} is not installed"
  done
  [[ "$(uname -s)" == Linux ]] || skip "the sandbox is Linux only"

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
      ui: { setStatus: (k, v) => { status[k] = v; } },
      invokeTool: async (params) => {
        out.invoked = params;
        const settings = /\/[^' ]*\/settings\/\d+\.json/.exec(params.command);
        if (settings) out.config = JSON.parse(readFileSync(settings[0], "utf8"));
        if (c.failToStart) throw new Error("not started");
        const proc = Bun.spawn(["bash", "-c", params.command], {
          cwd: c.cwd && existsSync(c.cwd) ? c.cwd : process.cwd(),
          stdout: "pipe", stderr: "pipe", env: { ...process.env, ...c.env },
        });
        if (c.killAfter) setTimeout(() => proc.kill("SIGTERM"), c.killAfter);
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
  for tool in bwrap socat rg fd; do
    command -v "${tool}" > /dev/null || missing="${tool}"
  done
  if [[ -z "${missing}" && -f "${cli}" ]] \
    && (cd "${PROJECT}" && node "${cli}" -s "${BASE}/probe.json" -c true) > /dev/null 2>&1; then
    SANDBOX_WORKS=true
  fi
  export SANDBOX_WORKS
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
  [[ -n "${SANDBOX_WORKS}" ]] || skip "no working bwrap, socat and sandbox-runtime here"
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
    "cat secrets/data/x.yaml", "cat top.age", "cat readme.txt"
    | {params: {command: .}, run: true}]')"
  chmod 700 "${FAKE_HOME}/Working/Enterprise/locked"
  run cat "${BASE}/out.jsonl"
  [[ "${output}" != *FAKE-* ]]
  [ "$(field .approval | sort -u)" = "write" ]
  [ "$(field '.result.stdout | select(. != "")')" = "plain" ]
  one 'ls -A /run | wc -l'
  [ "$(field .result.stdout)" = "0" ]
}

@test "a failed search for secrets stops the command" {
  need_sandbox
  sed 's#^const FD = .*#const FD = "/bin/false";#' "${EXT}" > "${BASE}/no-search.ts"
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
  one 'touch made.txt && t="$(mktemp)" && echo "${t}"'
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
  # /tmp holds the sandbox's own settings, a git directory the hooks.
  drive "$(jq -nc --arg h "${FAKE_HOME}" '["/", $h, ($h | sub("/[^/]+$"; "")), "\($h)/.ssh", "/tmp", "/srv/x/.git"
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

@test "commands take turns in a directory that has both .omp and .git, too" {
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
  sed "s#^const FD = .*#const FD = \"${fd}\";#" "${EXT}" > "${BASE}/flaky.ts"
  drive "$(jq -nc --arg b "${BASE}/fd-broken" --arg w "${worktree}" '[
    {params: {command: "echo one"}, run: true},
    {params: {command: "echo two"}, run: true, setup: "rm \($b)"},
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
  [ "$(wc -l < "${BASE}/home-searches")" = "2" ]
}

@test "in a subagent, what cannot be sandboxed runs outside without a question" {
  need_sandbox
  # Not wanted, but how omp treats a tier without a policy there: see the header.
  local repo="${FAKE_HOME}/subagent"
  mkdir -p "${repo}/deep"
  command git init -q "${repo}"
  drive "$(jq -nc --arg r "${repo}" '["\($r)/deep", $r]
    | map({cwd: ., params: {command: "ls | head"}, query: {prompts: false}, run: true})')"
  [ "$(field .approval)" = $'exec\nwrite' ]
  [ "$(jq -s -r '.[0].invoked.command' "${BASE}/out.jsonl")" = "ls | head" ]
  sed 's/sandbox-runtime/not-installed/g' "${EXT}" > "${BASE}/no-srt.ts"
  one 'ls | head' '{"query": {"prompts": false}}' "${BASE}/no-srt.ts"
  [ "$(field .approval)" = "exec" ]
  [ "$(field .invoked.command)" = "ls | head" ]
  # A rule that asks still has its policy, which omp refuses there.
  drive "$(jq -nc --arg r "${repo}" '[{cwd: "\($r)/deep", params: {command: "ls && git push"},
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
  # The write to rclone lands in the empty folder that hides it, and is lost.
  [ "$(field '.result.exit == 0')" = $'false\ntrue\nfalse\ntrue\nfalse\nfalse' ]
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

@test "config keeps the write approval mode the sandbox relies on" {
  [ "$(yq -r '.tools.approvalMode' "${BASE}/config.yml")" = "write" ]
}
