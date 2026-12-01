#!/usr/bin/env bash
# dyshellint disable=SC2154 the MOZILLA_* layout and PROFILE are set by the entry point
# @file mozilla_profile.sh
# @brief Shared machinery of the Gecko profile backups, `backup_firefox` and `backup_thunderbird`
# @description Firefox/Zen and Thunderbird/Betterbird keep the same shape of
# profile tree, and both tools do the same thing to it: copy the live data into
# the dotfiles, plain or encrypted. What differs between them is only the list
# of files each one cares about, so that list is all their entry points hold.
#
# Every function reads the profile layout from the variables below, which the
# entry point sets once from its chezmoi template. Encryption goes through
# `scripts/lib/dycrypt.sh`, which the entry point sources too.
#
# @env MOZILLA_APP_NAME string Name of the application, as the user configured it
# @env MOZILLA_PROCESS string Process to look for before touching any data
# @env MOZILLA_PROFILE_ROOT string Folder holding the live profiles
# @env MOZILLA_TEMPLATE_ROOT string Folder holding the `prefs` chezmoi templates
# @env MOZILLA_PROFILES array Profiles this installation knows about
# @env MOZILLA_IDENTITIES array Associative, the age identity encrypting each profile
# @env PROFILE string Profile the user selected, empty for all of them

# Empty until the entry point sets them; `mozilla_profile::run` refuses to
# start while one is still empty.
MOZILLA_APP_NAME="${MOZILLA_APP_NAME:-}"
MOZILLA_PROCESS="${MOZILLA_PROCESS:-}"
MOZILLA_PROFILE_ROOT="${MOZILLA_PROFILE_ROOT:-}"
MOZILLA_TEMPLATE_ROOT="${MOZILLA_TEMPLATE_ROOT:-}"
PROFILE="${PROFILE:-}"
declare -ga MOZILLA_PROFILES
declare -gA MOZILLA_IDENTITIES

# @env MOZILLA_FAILED_STORES number Paths that could not be stored
MOZILLA_FAILED_STORES=0

#######################################
# @description Folder of the live data of a profile
# @arg $1 string Profile
# @stdout Path of the profile folder
#######################################
function mozilla_profile::profile_dir {
  local profile
  dybatpho::expect_args profile -- "$@"
  dybatpho::path_join "${MOZILLA_PROFILE_ROOT}" "${profile}"
}

#######################################
# @description Folder of the `prefs` chezmoi templates of a profile
# @arg $1 string Profile
# @stdout Path of the template folder
#######################################
function mozilla_profile::prefs_template_dir {
  local profile
  dybatpho::expect_args profile -- "$@"
  dybatpho::path_join "${MOZILLA_TEMPLATE_ROOT}" "${profile}"
}

#######################################
# @description Check a profile against the one the user selected
# @arg $1 string Profile
# @exitcode 1 The user selected another profile
#######################################
function mozilla_profile::selected {
  local profile
  dybatpho::expect_args profile -- "$@"
  [[ -z "${PROFILE}" || "${PROFILE}" == "${profile}" ]]
}

#######################################
# @description Check the value of `--profile` against the known profiles
# @arg $1 string Value to validate, empty means every profile
# @exitcode 1 No profile goes by that name
#######################################
function mozilla_profile::validate_profile {
  local value
  dybatpho::expect_args value -- "$@"
  [[ -z "${value}" ]] && return 0
  dybatpho::array_contains MOZILLA_PROFILES "${value}" && return 0
  dybatpho::error "Profile must be one of: ${MOZILLA_PROFILES[*]}"
  return 1
}

#######################################
# @description Run a callback once per profile the user selected
# @arg $1 string Name of a function taking the profile as its only argument
#######################################
function mozilla_profile::for_each_profile {
  # Prefixed, since the callback runs in this scope and sees every local here.
  local __mozilla_profile_callback
  dybatpho::expect_args __mozilla_profile_callback -- "$@"
  local __mozilla_profile_each
  for __mozilla_profile_each in "${MOZILLA_PROFILES[@]}"; do
    if mozilla_profile::selected "${__mozilla_profile_each}"; then
      "${__mozilla_profile_callback}" "${__mozilla_profile_each}"
    else
      dybatpho::debug "Skip profile ${__mozilla_profile_each}, only ${PROFILE} is selected"
    fi
  done
}

#######################################
# @description Copy the preferences matching some patterns into a template
# @arg $1 string Template file to write
# @arg $2 string `prefs.js` of the profile
# @arg $@ string Patterns to look for, in the order they are written
#######################################
function mozilla_profile::extract_prefs {
  local output prefs_file
  dybatpho::expect_args output prefs_file -- "$@"
  shift 2

  # Collected apart from the template: writing the matches straight into it
  # would empty a good template as soon as one pattern stops matching, and
  # `prefs.js` drops a preference as soon as it holds its default value.
  local temp_file pattern
  dybatpho::create_temp temp_file ".js"
  for pattern in "$@"; do
    grep -e "${pattern}" -- "${prefs_file}" || true
  done >> "${temp_file}"

  if [[ ! -s "${temp_file}" ]]; then
    dybatpho::warn "No preference of ${prefs_file} matches $*, keeping ${output} as it is"
    return 0
  fi
  dybatpho::dry_run -- cp "${temp_file}" "${output}"
}

#######################################
# @description Hand existing paths to one `chezmoi add` call
# @arg $1 string Folder holding the paths, for the warning
# @arg $2 string Extra flag for `chezmoi add`, such as `--create`, or empty
# @arg $@ string Paths to add, taken literally
#######################################
function mozilla_profile::track {
  local folder flag
  dybatpho::expect_args folder flag -- "$@"
  shift 2

  # Several of these files only exist for some profiles or some versions of
  # the application, and chezmoi reports a missing path as an error.
  local path
  local -a paths=()
  for path in "$@"; do
    if [[ -e "${path}" ]]; then
      paths+=("${path}")
    else
      dybatpho::debug "No file at ${path}, nothing to track"
    fi
  done
  ((${#paths[@]})) || return 0

  if ! dybatpho::dry_run -- chezmoi add ${flag:+"${flag}"} ${paths[@]+"${paths[@]}"}; then
    dybatpho::warn "Cannot add ${#paths[@]} path(s) of ${folder}"
    MOZILLA_FAILED_STORES=$((MOZILLA_FAILED_STORES + 1))
  fi
}

#######################################
# @description Track files of a folder in the dotfiles as they are, as
#   `create_` files that chezmoi lays down once and never overwrites
# @arg $1 string Folder holding the files
# @arg $@ string Names of the files, relative to that folder, globs allowed
#######################################
function mozilla_profile::add {
  local folder
  dybatpho::expect_args folder -- "$@"
  shift

  # chezmoi does not expand a glob, so it is expanded here; a name matching
  # nothing is passed on as it is, for `track` to skip.
  local name pattern
  local -a matches paths=()
  for name in "$@"; do
    pattern="$(dybatpho::path_join "${folder}" "${name}")"
    mapfile -t matches < <(compgen -G "${pattern}" | sort || true)
    if ((${#matches[@]})); then
      paths+=(${matches[@]+"${matches[@]}"})
    else
      paths+=("${pattern}")
    fi
  done
  mozilla_profile::track "${folder}" "--create" ${paths[@]+"${paths[@]}"}
}

#######################################
# @description Track a whole folder of a profile in the dotfiles as it is,
#   without `--create`, the way its files are already kept
# @arg $1 string Folder holding the folder
# @arg $2 string Name of the folder
#######################################
function mozilla_profile::add_tree {
  local folder name
  dybatpho::expect_args folder name -- "$@"
  mozilla_profile::track "${folder}" "" "$(dybatpho::path_join "${folder}" "${name}")"
}

#######################################
# @description Encrypt files of a folder into the dotfiles with the identity
#   of the profile
# @arg $1 string Profile
# @arg $2 string Folder holding the files
# @arg $@ string Names of the files, relative to that folder, taken literally
# @note Each file runs in its own subshell, because `dybatpho::die` ends the
#   shell it runs in: one unreadable file would otherwise end the whole run.
#   The failures are counted and reported at the end instead.
# @note ponytail: every file costs a few `chezmoi source-path` calls, about a
#   second; resolve the folder once per batch if a run grows too slow.
#######################################
function mozilla_profile::store {
  local profile folder
  dybatpho::expect_args profile folder -- "$@"
  shift 2
  (($#)) || return 0

  local identity="${MOZILLA_IDENTITIES[${profile}]:-}"
  [[ -n "${identity}" ]] || dybatpho::die "No age identity is set for profile ${profile}"

  local name
  for name in "$@"; do
    if ! dybatpho::is file "$(dybatpho::path_join "${folder}" "${name}")"; then
      dybatpho::debug "No file ${name} in ${folder}, nothing to encrypt"
      continue
    fi
    if ! (dycrypt::encrypt_file "${identity}" "${name}" "${folder}" "create" false false); then
      dybatpho::warn "Cannot encrypt ${name} of ${folder}"
      MOZILLA_FAILED_STORES=$((MOZILLA_FAILED_STORES + 1))
    fi
  done
}

#######################################
# @description Encrypt every file under a folder into the dotfiles
# @arg $1 string Profile
# @arg $2 string Folder to walk, skipped when it does not exist
# @arg $@ string Extra `find` predicates narrowing the files to take
#######################################
function mozilla_profile::store_tree {
  local profile root
  dybatpho::expect_args profile root -- "$@"
  shift 2

  if ! dybatpho::is dir "${root}"; then
    dybatpho::debug "Folder ${root} does not exist, nothing to encrypt"
    return 0
  fi

  # Null separated so that a space in a profile path cannot split one name in
  # two. A folder `find` cannot fully read still hands over what it did read,
  # and counts as a failure so the run does not end in success.
  local list
  local -a files=()
  dybatpho::create_temp list ".list"
  if ! command find "${root}" -type f "$@" -print0 > "${list}"; then
    dybatpho::warn "Cannot read every folder under ${root}"
    MOZILLA_FAILED_STORES=$((MOZILLA_FAILED_STORES + 1))
  fi
  mapfile -d '' -t files < "${list}"

  local file
  for file in ${files[@]+"${files[@]}"}; do
    mozilla_profile::store "${profile}" "$(dybatpho::path_dirname "${file}")" \
      "$(dybatpho::path_basename "${file}")"
  done
}

#######################################
# @description Run the tool: update the dotfiles from the live data
# @arg $1 string Name of the function updating the dotfiles of one profile
#######################################
function mozilla_profile::run {
  # Prefixed, since the update function runs in this scope.
  local __mozilla_profile_update
  dybatpho::expect_args __mozilla_profile_update -- "$@"

  # An empty process would match every process, an empty root every path.
  local __mozilla_profile_var
  for __mozilla_profile_var in MOZILLA_APP_NAME MOZILLA_PROCESS MOZILLA_PROFILE_ROOT MOZILLA_TEMPLATE_ROOT; do
    [[ -n "${!__mozilla_profile_var}" ]] || dybatpho::die "${__mozilla_profile_var} is not set"
  done
  ((${#MOZILLA_PROFILES[@]})) || dybatpho::die "MOZILLA_PROFILES is empty"

  # Copying a profile out from under a running application reads half written
  # databases, so this is where the tool stops. pgrep answers 1 for "none";
  # anything else but 0 is an error, which must not pass for "not running".
  local __mozilla_profile_pgrep=0
  pgrep -f "${MOZILLA_PROCESS}" > /dev/null || __mozilla_profile_pgrep=$?
  case "${__mozilla_profile_pgrep}" in
    0) dybatpho::die "${MOZILLA_APP_NAME} is running, close it before a backup" ;;
    1) ;;
    *) dybatpho::die "Cannot tell whether ${MOZILLA_APP_NAME} is running (pgrep exit ${__mozilla_profile_pgrep})" ;;
  esac
  dybatpho::header "Update ${MOZILLA_APP_NAME} settings"
  mozilla_profile::for_each_profile "${__mozilla_profile_update}"
  ((MOZILLA_FAILED_STORES == 0)) \
    || dybatpho::die "${MOZILLA_FAILED_STORES} path(s) could not be stored, the dotfiles are not up to date"
  dybatpho::success "Update ${MOZILLA_APP_NAME} settings"
}
