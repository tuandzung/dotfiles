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
import { appendFileSync, readFileSync } from "node:fs";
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
  pi.on("session_start", async () => {
    for (const c of JSON.parse(readFileSync(`${base}/cases.json`, "utf8"))) {
      const out = { registered: tool !== undefined };
      const ctx = {
        cwd: c.cwd ?? process.cwd(),
        hasUI: true,
        ui: { setStatus: (k, v) => { status[k] = v; } },
        invokeTool: async (params) => {
          out.invoked = params;
          const proc = Bun.spawn(["bash", "-c", params.command], {
            cwd: process.cwd(), stdout: "pipe", stderr: "pipe", env: { ...process.env, ...c.env },
          });
          if (c.killAfter) setTimeout(() => proc.kill("SIGTERM"), c.killAfter);
          const [stdout, stderr] = await Promise.all([
            new Response(proc.stdout).text(), new Response(proc.stderr).text(),
          ]);
          return { stdout, stderr, exit: await proc.exited };
        },
      };
      try {
        await emit("session_start", {}, ctx);
        out.status = status.sandbox ?? null;
        if (tool) {
          out.approval = tool.approval(c.params, undefined, undefined);
          out.schema = Object.keys(tool.parameters.toJsonSchema().properties);
          if (c.breakAfterApproval) ctx.cwd = "/";
          if (c.run) out.result = await tool.execute("id", c.params, undefined, undefined, ctx);
        }
      } catch (error) {
        out.error = String(error);
      }
      appendFileSync(`${base}/out.jsonl`, `${JSON.stringify(out)}\n`);
    }
    await emit("session_shutdown", {}, {});
    process.exit(0);
  });
}
EOF

  export EXT="${BASE}/sandbox.ts"
  SANDBOX_WORKS=""
  drive '[{"params":{"command":"true"},"run":true}]'
  [[ "$(jq -r '.result.exit' "${BASE}/out.jsonl")" != 0 || "$(jq -r '.approval' "${BASE}/out.jsonl")" != write ]] \
    || SANDBOX_WORKS=true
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
  python3 -c 'import socket,sys,time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(60)' "${sock}" 3>&- &
  pid=$!
  until [[ -S "${sock}" ]]; do sleep 0.1; done
  one "python3 -c 'import socket; socket.socket(socket.AF_UNIX).connect(\"${sock}\"); print(\"CONNECTED\")'"
  kill "${pid}"
  [ "$(field .approval)" = "write" ]
  [ "$(field .result.stdout)" = "" ]
  [ "$(field .result.exit)" != "0" ]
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
  one 'sleep 4; touch late.txt' '{"killAfter":1000}'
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

@test "config keeps the write approval mode the sandbox relies on" {
  [ "$(yq -r '.tools.approvalMode' "${BASE}/config.yml")" = "write" ]
}
