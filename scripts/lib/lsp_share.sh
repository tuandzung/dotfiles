# @file lsp_share.sh
# @brief Launch a language server that neovim and omp share
# @description Neovim and every omp session start their own language servers,
# so one project open in both is indexed twice. `lsp-share` instead makes sure
# one `lspmux server` runs, starting it in the background when none does
# (`mcp_share::ensure_server`), then `exec`s `lspmux client`, which joins the
# language server already running for the same command and workspace. Whenever
# sharing is not possible it runs the language server directly. stdout is the
# LSP pipe: nothing here may write to it.
# Sourced (not executed); the caller sources dybatpho with the `lock` module
# and `mcp_share.sh` first and owns strict mode.
# shellcheck shell=bash

#######################################
# @description Print the absolute path of a program: Mason's copy first, then the one on PATH
# @arg $1 string Path of the launcher as it was called, never a result
# @arg $2 string Name of the program, or a path to it
# @stdout Path of the program
# @exitcode 1 There is no such program
#######################################
function lsp_share::resolve {
  local launcher program candidate
  dybatpho::expect_args launcher program -- "$@"
  while IFS= read -r candidate; do
    # lspmux would look a relative path up from its own directory.
    [[ "${candidate}" == /* ]] || candidate="${PWD}/${candidate}"
    # A link to the launcher is the launcher too: running it would never end.
    if [[ -f "${candidate}" && -x "${candidate}" && ! "${candidate}" -ef "${launcher}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done < <(
    if [[ "${program}" == */* ]]; then
      printf '%s\n' "${program}"
    else
      printf '%s\n' "${HOME}/.local/share/nvim/mason/bin/${program}"
      type -aP "${program}"
    fi
  )
  return 1
}

#######################################
# @description Run the lspmux server, detached from the caller's stdio and environment
# @arg $1 string Path of lspmux
# @arg $2 string Log file
#######################################
function lsp_share::serve {
  local lspmux log
  dybatpho::expect_args lspmux log -- "$@"
  # Every language server inherits this environment, whichever project it
  # serves: nothing of the project that came first may be in it.
  local data="${HOME}/.local/share"
  local path="${data}/nvim/mason/bin:${HOME}/.local/bin"
  # Before the shims: a shim refuses to run in a project whose mise config is
  # not trusted, and most of Mason's servers need node.
  path+=":${data}/mise/installs/node/latest/bin:${data}/mise/shims"
  path+=":${HOME}/.cargo/bin:${HOME}/.go/bin"
  local name
  for name in /opt/homebrew /home/linuxbrew/.linuxbrew /opt /snap; do
    [[ ! -d "${name}/bin" ]] || path+=":${name}/bin"
  done
  local -a environment=(
    "PATH=${path}:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"
    "GOPATH=${HOME}/.go"
  )
  # No TMPDIR: that of a session can go away with it.
  for name in HOME USER LOGNAME SHELL LANG LC_ALL SSH_AUTH_SOCK \
    XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR; do
    [[ -z "${!name-}" ]] || environment+=("${name}=${!name}")
  done
  # Whoever can connect can run any command as this user. The directory of the
  # socket, for the owner only, is what keeps others out: a umask would also
  # apply to the files language servers write into projects.
  # Not the directory of the session that starts it, which may be deleted.
  # dyshellint disable=BSG091 runs in a background job that ends in exec
  cd "${HOME}" || return 1
  # lspmux removes a stale socket before it listens. This runs under the lock
  # of mcp_share::ensure_server, and only when no server does, so the socket
  # is never one in use.
  exec env -i "${environment[@]}" "${lspmux}" server < /dev/null &> "${log}"
}

#######################################
# @description Succeed once the lspmux server answers. Reads `lspmux` and `deadline` of lsp_share::ensure_server
# @arg $1 number 0 to ask once, else keep asking until the deadline
#######################################
function lsp_share::probe {
  local wait
  dybatpho::expect_args wait -- "$@"
  local fd pid left answer
  while :; do
    # It answers no one while a language server starts, which never ends when
    # that one hangs. exec, so that the kill leaves nothing behind.
    exec {fd}< <(exec "${lspmux}" status < /dev/null 2> /dev/null)
    pid=$!
    left=$((deadline - SECONDS))
    answer=0
    # Until the end of its output, as it prints nothing without a language server.
    read -r -d '' -t "$((left > 0 ? left : 1))" -u "${fd}" _ || answer=$?
    exec {fd}<&-
    # Above 128: timed out.
    ((answer <= 128)) || kill -KILL "${pid}" 2> /dev/null || true
    ! wait "${pid}" 2> /dev/null || return 0
    ((10#${wait} > 0 && SECONDS < deadline)) || return 1
    sleep 0.1
  done
}

#######################################
# @description Make sure the shared lspmux server answers, starting one if none does
# @arg $1 string Path of lspmux
# @arg $2 number Seconds this may take
# @exitcode 0 The server answers
# @exitcode 1 There is none to share
#######################################
function lsp_share::ensure_server {
  local lspmux wait
  dybatpho::expect_args lspmux wait -- "$@"
  local deadline=$((SECONDS + 10#${wait}))
  local state_dir="${HOME}/.local/state/lsp-share"
  # Without its config lspmux listens on a TCP port open to every local user.
  local config socket="Unix(\"${state_dir}/lspmux.sock\""
  config="$("${lspmux}" config 2> /dev/null < /dev/null)" || return 1
  config="${config//[[:space:]]/}"
  socket="${socket//[[:space:]]/}"
  [[ "${config}" == *"listen:${socket}"* && "${config}" == *"connect:${socket}"* ]] || return 1
  local pid_file="${state_dir}/serve.pid" pid
  if dybatpho::pid_file_is_running "${pid_file}"; then
    pid="$(< "${pid_file}")"
    # `lsp-share` is this launcher, just before it becomes the server.
    case "$(ps -o args= -p "${pid}" 2> /dev/null)" in
      *"lspmux server"* | *lsp-share*)
        lsp_share::probe 1
        return
        ;;
      "") ;; # ended since, or a sandbox hides it
      # The file outlives a reboot, after which its pid can be another program's.
      *) dybatpho::pid_file_remove "${pid_file}" "${pid}" ;;
    esac
  fi
  lsp_share::probe 0 && return 0
  local left=$((deadline - SECONDS))
  ((left > 0)) || return 1
  mcp_share::ensure_server "${state_dir}" "${left}" lsp_share::probe lsp_share::serve "${lspmux}" \
    && lsp_share::probe 0
}

#######################################
# @description Run a language server, sharing it when possible
# @arg $1 string Path of the launcher as it was called: under a name other than `lsp-share`, that name is the server
# @arg $@ string The server, unless the launcher's name gives it, then its arguments
# @env LSP_SHARE_WAIT number [default: 5] Seconds to wait for the lspmux server before running unshared
# @env VIRTUAL_ENV string pyright runs unshared when this is set
# @stderr One line when there is no lspmux server to share through
# @exitcode 127 There is no such language server
#######################################
function lsp_share::main {
  local launcher
  dybatpho::expect_args launcher -- "$@"
  shift
  local server="${launcher##*/}"
  if [[ "${server}" == lsp-share ]]; then
    (($#)) || dybatpho::die "Usage: lsp-share <server> [args...]" 2
    server="$1"
    shift
  fi
  local path
  path="$(lsp_share::resolve "${launcher}" "${server}")" \
    || dybatpho::die "Language server not found: ${server}" 127
  # A shared pyright does not get this environment, so it would not see the
  # packages installed there.
  if [[ "${path##*/}" == pyright-langserver && -n "${VIRTUAL_ENV-}" ]]; then
    exec "${path}" "$@"
  fi
  local lspmux
  # In a subshell: a `die` in there must not take the language server with it.
  if lspmux="$(lsp_share::resolve "${launcher}" lspmux)" \
    && (lsp_share::ensure_server "${lspmux}" "${LSP_SHARE_WAIT:-5}") > /dev/null; then
    exec "${lspmux}" client --server-path "${path}" -- "$@"
  fi
  dybatpho::warn "No lspmux server to share ${server} through, running it directly"
  exec "${path}" "$@"
}
