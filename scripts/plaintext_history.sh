#!/usr/bin/env bash
# @file plaintext_history.sh
# @brief List the plaintext browser data left in the history of a profile repository
# @description Once `backup_firefox` or `backup_thunderbird` stores a profile's
# databases encrypted, the plaintext copies committed before still sit in the
# history of the profile repository. This reads a mirror clone of that
# repository, writes every such path ever committed to a file, and prints the
# `git filter-repo` command that would remove them, with the checks to run
# after it. It runs neither the rewrite nor the push.
#
# One repository holds several profiles, one per branch, and a rewrite covers
# them all; a branch whose tip still holds plaintext belongs to a profile that
# is not backed up yet, and rewriting would drop its only stored copy. Such a
# branch stops the script before any command is printed.
SCRIPT_DIR="$(realpath "$(dirname "${BASH_SOURCE[0]}")")"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/dybatpho/init.sh
. "${SCRIPT_DIR}/lib/dybatpho/init.sh" --modules cli || exit 1
dybatpho::register_common_handlers

# Plaintext the backups now encrypt; encrypted sources and the `.keep`
# placeholders of empty folders stay.
PLAINTEXT_RE='^(create_(places|favicons|storage|cookies)\.sqlite|storage/default/moz-extension\+\+\+.*)$'
KEEP_RE='(^|/)((create|modify)_)?encrypted_|(^|/)\.keep$'

#######################################
# @description Print the plaintext paths of a list of paths, one per line
# @noargs
# @stdin Paths, one per line
# @stdout The paths that are plaintext browser data
#######################################
function _plaintext_only {
  grep -E -- "${PLAINTEXT_RE}" | grep -Ev -- "${KEEP_RE}" || true
}

#######################################
# @description Find the plaintext paths and print the rewrite to run
# @noargs
#######################################
# dyshellint disable=SC2154 MIRROR and OUTPUT are set by the option parser
function _main {
  [[ "$(git -C "${MIRROR}" rev-parse --is-bare-repository 2> /dev/null)" == "true" ]] \
    || dybatpho::die "${MIRROR} is not a bare clone; make one with: git clone --mirror <url> ${MIRROR}"
  MIRROR="$(realpath "${MIRROR}")"
  local output="${OUTPUT:-${MIRROR%/}-plaintext-paths.txt}"

  local branch tip_paths
  local -a branches=() unready=()
  mapfile -t branches < <(git -C "${MIRROR}" for-each-ref --format='%(refname:short)' refs/heads)
  for branch in ${branches[@]+"${branches[@]}"}; do
    tip_paths="$(git -C "${MIRROR}" -c core.quotePath=false ls-tree -r --name-only "${branch}" | _plaintext_only)"
    if [[ -n "${tip_paths}" ]]; then
      dybatpho::error "Branch ${branch} still holds plaintext at its tip, e.g. ${tip_paths%%$'\n'*}"
      unready+=("${branch}")
    fi
  done
  ((${#unready[@]} == 0)) \
    || dybatpho::die "Back up and push ${unready[*]-} first: a rewrite now would drop their only stored copy"

  git -C "${MIRROR}" -c core.quotePath=false log --all --format= --name-only \
    | sort -u | _plaintext_only > "${output}"
  local count
  count="$(wc -l < "${output}")"
  if ((count == 0)); then
    dybatpho::success "No plaintext browser data in the history of ${MIRROR}"
    return 0
  fi
  dybatpho::info "${count} plaintext path(s) written to ${output}; read them before rewriting"

  cat << EOF
# Rewrite, in the mirror only:
cd $(printf '%q' "${MIRROR}")
git filter-repo --invert-paths --paths-from-file $(printf '%q' "${output}")
# Each branch tip must list encrypted files and no plaintext:
for b in \$(git for-each-ref --format='%(refname:short)' refs/heads); do
  echo "== \$b"
  git ls-tree -r --name-only "\$b" | grep -E 'sqlite'
done
# Then, only once that looks right:
git remote add origin <url> && git push --force --mirror origin
EOF
}

#######################################
# @description Spec of plaintext_history.sh
# @noargs
#######################################
# dyshellint disable=BSG159 runs from the checkout; the commit is its version
function _spec_main {
  dybatpho::opts::setup "List plaintext browser data in a profile repository's history" MAIN_ARGS \
    action:"_main"
  dybatpho::opts::arg "Mirror clone of the profile repository (git clone --mirror)" MIRROR
  dybatpho::opts::param "File to write the paths to, default <mirror>-plaintext-paths.txt" \
    OUTPUT --output -o init:=""
  dybatpho::opts::param "Log level" LOG_LEVEL --log-level -l init:="info" \
    validate:"dybatpho::validate_log_level \$OPTARG"
  dybatpho::opts::disp "Show help" --help -h action:"dybatpho::generate_help _spec_main"
}

dybatpho::generate_from_spec _spec_main "$@"
