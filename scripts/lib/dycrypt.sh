#!/usr/bin/env bash
# @file dycrypt.sh
# @brief Encrypt and decrypt the secrets of this repository with a single age identity
# @description Two storage layouts share one pair of operations:
#
#   - *data*: plaintext and ciphertext live side by side under
#     `secrets/data/<identity>/`, and the ciphertext is the plaintext plus
#     `.age`;
#   - *target*: the plaintext is a live file somewhere under `$HOME` or `/`,
#     and the ciphertext goes into the chezmoi source tree, inside the source
#     folder chezmoi already keeps for that file's folder.
#
# Both layouts resolve to the same (plaintext, ciphertext) pair, so `encrypt`
# and `decrypt` are the same code walked in opposite directions.
#
# @env DYCRYPT_DOTFILES_DIR string Root of this repository, set by the caller;
#   `dycrypt::check_prerequisites` refuses an empty one before any path is built
DYCRYPT_DOTFILES_DIR="${DYCRYPT_DOTFILES_DIR:-}"
# @env DYCRYPT_AGE_EXT string Extension of an age encrypted file
DYCRYPT_AGE_EXT=".age"

#######################################
# @description Fail unless `age` and the repository root are usable
# @noargs
#######################################
function dycrypt::check_prerequisites {
  dybatpho::is command age > /dev/null \
    || dybatpho::die "age is not installed, cannot work with encrypted secrets"
  dybatpho::is dir "${DYCRYPT_DOTFILES_DIR:-}" \
    || dybatpho::die "DYCRYPT_DOTFILES_DIR '${DYCRYPT_DOTFILES_DIR:-}' is not a directory"
}

#######################################
# @description Check that an identity can be used as a path component
# @arg $1 string Identity type
# @exitcode 1 The identity is empty or holds a character that could escape its folder
#######################################
function dycrypt::validate_identity {
  local identity
  dybatpho::expect_args identity -- "$@"
  if [[ ! "${identity}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    dybatpho::error "Identity type '${identity}' must only hold letters, digits, '.', '_' or '-'"
    return 1
  fi
}

#######################################
# @description Resolve the age identity key of an identity type
# @arg $1 string Variable name that receives the key path
# @arg $2 string Identity type, also the file name of its key, as
#   `.chezmoi.yaml.tmpl` lists them under `age.identities`
#######################################
function dycrypt::identity_key {
  # Every name here carries the private prefix: this function writes into the
  # caller's scope, and a plain local of the caller's name would swallow it.
  local __dycrypt_ik_var __dycrypt_ik_identity
  dybatpho::expect_args __dycrypt_ik_var __dycrypt_ik_identity -- "$@"
  dycrypt::validate_identity "${__dycrypt_ik_identity}" || dybatpho::die "Invalid identity type"

  local __dycrypt_ik_path
  __dycrypt_ik_path="$(dybatpho::path_join "${HOME}" ".config" "chezmoi" "${__dycrypt_ik_identity}")"
  dybatpho::is file "${__dycrypt_ik_path}" \
    || dybatpho::die "No age identity for '${__dycrypt_ik_identity}', expected a key at ${__dycrypt_ik_path}"
  # Reports a key readable by anyone else before it is used, not after.
  dybatpho::secret_check_permission "${__dycrypt_ik_path}" \
    || dybatpho::die "The age identity ${__dycrypt_ik_path} is open to others"
  printf -v "${__dycrypt_ik_var}" '%s' "${__dycrypt_ik_path}"
}

#######################################
# @description Source path chezmoi currently keeps for a target, if any
# @arg $1 string Variable name that receives the source path, empty when unmanaged
# @arg $2 string Target path
#######################################
function dycrypt::managed_source {
  local __dycrypt_ms_var __dycrypt_ms_target
  dybatpho::expect_args __dycrypt_ms_var __dycrypt_ms_target -- "$@"
  local __dycrypt_ms_source
  __dycrypt_ms_source="$(chezmoi source-path "${__dycrypt_ms_target}" 2> /dev/null)" || __dycrypt_ms_source=""
  printf -v "${__dycrypt_ms_var}" '%s' "${__dycrypt_ms_source}"
}

#######################################
# @description Resolve the ciphertext of a live file under the chezmoi source tree
# @arg $1 string Variable name that receives the ciphertext path
# @arg $2 string Plaintext path
# @arg $3 string Attributes of the chezmoi source file, separated by `,`
# @note Under `$HOME`, the folder part comes from `chezmoi source-path` of the
#   nearest folder chezmoi manages, so the ciphertext lands next to the files
#   already there (`dot_config`, a submodule, `exact_`, whatever this tree
#   uses); only the folders below it and the file name are spelled by
#   `chezmoi_attrs::source_path`. Elsewhere, the whole path is spelled by it.
# @note ponytail: one `chezmoi source-path` call per missing folder level, each
#   reading the whole source state; fine for a handful of levels.
#######################################
function dycrypt::target_cipher {
  local __dycrypt_tc_var __dycrypt_tc_plain __dycrypt_tc_attributes
  dybatpho::expect_args __dycrypt_tc_var __dycrypt_tc_plain __dycrypt_tc_attributes -- "$@"

  local __dycrypt_tc_source __dycrypt_tc_cipher
  if [[ "${__dycrypt_tc_plain}" != "${HOME}"/* ]]; then
    chezmoi_attrs::source_path __dycrypt_tc_source "${__dycrypt_tc_plain}" "${__dycrypt_tc_attributes}" \
      || dybatpho::die "Cannot derive the chezmoi source path of ${__dycrypt_tc_plain}"
    __dycrypt_tc_cipher="$(dybatpho::path_join "${DYCRYPT_DOTFILES_DIR}" "${__dycrypt_tc_source}${DYCRYPT_AGE_EXT}")"
    printf -v "${__dycrypt_tc_var}" '%s' "${__dycrypt_tc_cipher}"
    return 0
  fi

  local __dycrypt_tc_dir __dycrypt_tc_tail="" __dycrypt_tc_folder
  __dycrypt_tc_dir="$(dybatpho::path_dirname "${__dycrypt_tc_plain}")"
  until __dycrypt_tc_folder="$(chezmoi source-path "${__dycrypt_tc_dir}" 2> /dev/null)"; do
    # `$HOME` itself always resolves while the source state is readable; when
    # it does not, guessing a folder would write the secret somewhere wrong.
    [[ "${__dycrypt_tc_dir}" != "${HOME}" ]] \
      || dybatpho::die "chezmoi cannot resolve the source folder of ${HOME}, is the source state consistent?"
    __dycrypt_tc_tail="$(dybatpho::path_basename "${__dycrypt_tc_dir}")/${__dycrypt_tc_tail}"
    __dycrypt_tc_dir="$(dybatpho::path_dirname "${__dycrypt_tc_dir}")"
  done

  # Spelled as if it sat right under `$HOME`, then moved under the folder found.
  chezmoi_attrs::source_path __dycrypt_tc_source \
    "${HOME}/${__dycrypt_tc_tail}$(dybatpho::path_basename "${__dycrypt_tc_plain}")" \
    "${__dycrypt_tc_attributes}" \
    || dybatpho::die "Cannot derive the chezmoi source path of ${__dycrypt_tc_plain}"
  __dycrypt_tc_cipher="$(dybatpho::path_join "${__dycrypt_tc_folder}" "${__dycrypt_tc_source#home/}${DYCRYPT_AGE_EXT}")"
  printf -v "${__dycrypt_tc_var}" '%s' "${__dycrypt_tc_cipher}"
}

#######################################
# @description Resolve the plaintext and ciphertext paths of a secret
# @arg $1 string Variable name that receives the plaintext path
# @arg $2 string Variable name that receives the ciphertext path
# @arg $3 string Identity type
# @arg $4 string File name
# @arg $5 string Folder of the plaintext, or `data` for the secrets data store
# @arg $6 string Attributes of the chezmoi source file, separated by `,`
#######################################
function dycrypt::resolve_paths {
  # See `dycrypt::identity_key` for why every name carries the private prefix.
  local __dycrypt_rp_plain_var __dycrypt_rp_cipher_var __dycrypt_rp_identity
  local __dycrypt_rp_filename __dycrypt_rp_folder __dycrypt_rp_attributes
  dybatpho::expect_args __dycrypt_rp_plain_var __dycrypt_rp_cipher_var __dycrypt_rp_identity \
    __dycrypt_rp_filename __dycrypt_rp_folder __dycrypt_rp_attributes -- "$@"
  dycrypt::check_prerequisites
  dycrypt::validate_identity "${__dycrypt_rp_identity}" || dybatpho::die "Invalid identity type"

  __dycrypt_rp_filename="$(dybatpho::trim "${__dycrypt_rp_filename}")"
  [[ -n "${__dycrypt_rp_filename}" ]] || dybatpho::die "File name must not be empty"
  # A file name stays inside its folder: the data store is one folder per identity.
  if [[ "${__dycrypt_rp_filename}" == /* || "/${__dycrypt_rp_filename}/" == */../* ]]; then
    dybatpho::die "File name ${__dycrypt_rp_filename} must stay inside its folder"
  fi

  local __dycrypt_rp_plain __dycrypt_rp_cipher
  if [[ "${__dycrypt_rp_folder}" == "data" ]]; then
    __dycrypt_rp_plain="$(dybatpho::path_join "${DYCRYPT_DOTFILES_DIR}" "secrets" "data" \
      "${__dycrypt_rp_identity}" "${__dycrypt_rp_filename}")"
    __dycrypt_rp_cipher="${__dycrypt_rp_plain}${DYCRYPT_AGE_EXT}"
  else
    __dycrypt_rp_plain="$(dybatpho::path_join "${__dycrypt_rp_folder}" "${__dycrypt_rp_filename}")"
    dycrypt::target_cipher __dycrypt_rp_cipher "${__dycrypt_rp_plain}" \
      "${__dycrypt_rp_attributes:+${__dycrypt_rp_attributes},}encrypted"
  fi

  printf -v "${__dycrypt_rp_plain_var}" '%s' "${__dycrypt_rp_plain}"
  printf -v "${__dycrypt_rp_cipher_var}" '%s' "${__dycrypt_rp_cipher}"
}

#######################################
# @description Check whether a ciphertext already holds the plaintext
# @arg $1 string Plaintext path
# @arg $2 string Ciphertext path
# @arg $3 string Identity key path
# @exitcode 1 Either file is missing, the ciphertext cannot be read, or they differ
# @note Armored age output is not reproducible, so the ciphertext has to be
#   decrypted to be compared. A ciphertext that cannot be decrypted counts as
#   out of date: that is exactly the case a re-encryption repairs.
#######################################
function dycrypt::is_up_to_date {
  local plain cipher key
  dybatpho::expect_args plain cipher key -- "$@"

  dybatpho::is file "${plain}" || return 1
  dybatpho::is file "${cipher}" || return 1

  local temp_file
  dybatpho::create_temp temp_file ".tmp"
  if ! age -d -i "${key}" -o "${temp_file}" "${cipher}" 2> /dev/null; then
    dybatpho::debug "Cannot decrypt ${cipher} with ${key}, treating it as outdated"
    return 1
  fi
  cmp -s "${plain}" "${temp_file}"
}

#######################################
# @description Check for a dry run the way `dybatpho::dry_run` does, so a
#   check skipped in a dry run is never skipped while the commands run for real
# @noargs
# @exitcode 1 Commands run for real
#######################################
function dycrypt::is_dry_run {
  dybatpho::is true "${DYBATPHO_DRY_RUN:-${DRY_RUN:-false}}"
}

#######################################
# @description Create the parent folder of a path, unless this is a dry run
# @arg $1 string Path whose parent folder is needed
#######################################
function dycrypt::ensure_parent {
  local path parent
  dybatpho::expect_args path -- "$@"
  parent="$(dybatpho::path_dirname "${path}")"
  if dycrypt::is_dry_run; then
    dybatpho::debug "Would create folder ${parent}"
  else
    dybatpho::ensure_dir "${parent}" > /dev/null || dybatpho::die "Cannot create folder ${parent}"
  fi
}

#######################################
# @description Encrypt a plaintext into its ciphertext
# @arg $1 string Identity type
# @arg $2 string Plaintext path
# @arg $3 string Ciphertext path
# @arg $4 string Re-encrypt even when the ciphertext is up to date
# @arg $5 string Remove the plaintext once it is encrypted
# @note Callers run this inside `if ! ( ... )`, where bash suspends `set -e`,
#   so every step that can fail ends in `dybatpho::die` on its own. Nothing is
#   removed until the ciphertext is proven to decrypt back to the plaintext.
#######################################
function dycrypt::encrypt {
  local identity plain cipher force remove
  dybatpho::expect_args identity plain cipher force remove -- "$@"
  dycrypt::check_prerequisites

  local key
  dycrypt::identity_key key "${identity}"
  dybatpho::is file "${plain}" || dybatpho::die "Input ${plain} is not a file"

  if dybatpho::is false "${force}" && dycrypt::is_up_to_date "${plain}" "${cipher}" "${key}"; then
    dybatpho::debug "Output file ${cipher} is up to date"
  else
    dybatpho::info "Encrypt ${plain} to ${cipher}"
    dycrypt::ensure_parent "${cipher}"
    # Written beside, checked, then moved over, so a failure never replaces a
    # good ciphertext. The leading dot keeps a leftover out of chezmoi's sight.
    local temp
    temp="$(dybatpho::path_dirname "${cipher}")/.$(dybatpho::path_basename "${cipher}").tmp"
    if ! dybatpho::dry_run -- age -e -a -i "${key}" -o "${temp}" "${plain}"; then
      rm -f -- "${temp}"
      dybatpho::die "age cannot encrypt ${plain}"
    fi
    if ! dycrypt::is_dry_run && ! dycrypt::is_up_to_date "${plain}" "${temp}" "${key}"; then
      rm -f -- "${temp}"
      dybatpho::die "The new ciphertext of ${plain} does not decrypt back to it"
    fi
    if ! dybatpho::dry_run -- mv -f -- "${temp}" "${cipher}"; then
      rm -f -- "${temp}"
      dybatpho::die "Cannot move the ciphertext into ${cipher}"
    fi
  fi

  if dybatpho::is true "${remove}"; then
    dybatpho::info "Remove input file ${plain}"
    dybatpho::dry_run -- rm -f -- "${plain}" || dybatpho::die "Cannot remove ${plain}"
  fi
}

#######################################
# @description Check whether a chezmoi source file is an encrypted one
# @arg $1 string Source path
# @exitcode 1 A plain source, even one whose name ends in `.age`
# @note chezmoi reads `encrypted_` after an optional `create_` or `modify_`,
#   and strips `.age` only from such a file; a plain `token.age` stays plain.
#######################################
function dycrypt::is_encrypted_source {
  local source name
  dybatpho::expect_args source -- "$@"
  name="$(dybatpho::path_basename "${source}")"
  [[ "${name}" =~ ^((create|modify)_)?encrypted_ && "${name}" == *"${DYCRYPT_AGE_EXT}" ]]
}

#######################################
# @description Make a path absolute and drop `.`, `..` and repeated `/`,
#   without resolving links (GNU `realpath -m -s`, which macOS lacks)
# @arg $1 string Path, which need not exist
# @stdout Absolute path
#######################################
function dycrypt::absolute_path {
  local path
  dybatpho::expect_args path -- "$@"
  [[ "${path}" == /* ]] || path="${PWD}/${path}"
  dybatpho::path_normalize "${path}"
}

#######################################
# @description Resolve an existing folder, links included (GNU `realpath -e`,
#   which macOS lacks)
# @arg $1 string Folder
# @stdout Physical path of the folder
# @exitcode 1 The folder does not exist
#######################################
function dycrypt::physical_dir {
  local dir
  dybatpho::expect_args dir -- "$@"
  (CDPATH='' cd -P -- "${dir}" 2> /dev/null && pwd -P)
}

#######################################
# @description Remove the plaintext source a ciphertext now replaces
# @arg $1 string Source path chezmoi kept for the target before encryption, may be empty
# @arg $2 string Ciphertext path now holding the target
# @note chezmoi refuses a target with two sources ("inconsistent state"), so a
#   plaintext source left next to its ciphertext breaks every chezmoi command.
#   Only a plain file inside this repository is removed; git history still
#   holds it until the owner of that history rewrites it.
# @exitcode 1 The source cannot be removed, so chezmoi is left with two sources
#######################################
function dycrypt::retire_source {
  local previous cipher
  dybatpho::expect_args previous cipher -- "$@"
  [[ -n "${previous}" ]] || return 0
  # An empty root would make every absolute path count as inside it.
  dycrypt::check_prerequisites

  previous="$(dycrypt::absolute_path "${previous}")"
  cipher="$(dycrypt::absolute_path "${cipher}")"
  if [[ "${previous}" == "${cipher}" ]] || dycrypt::is_encrypted_source "${previous}"; then
    return 0
  fi
  # The folder is resolved for real, so a linked folder cannot lead outside the
  # repository; the file itself is not, and a link there is refused, so the
  # file it points at is never the one removed.
  local root folder
  root="$(dycrypt::physical_dir "${DYCRYPT_DOTFILES_DIR}")" || return 1
  folder="$(dycrypt::physical_dir "$(dybatpho::path_dirname "${previous}")")" || folder=""
  if [[ -z "${folder}" || "${folder}/" != "${root}"/* || -L "${previous}" ]] \
    || ! dybatpho::is file "${previous}"; then
    dybatpho::error "Not removing ${previous}: not a plain file inside ${root}, remove it by hand"
    return 1
  fi
  dybatpho::info "Remove plaintext source ${previous}, now encrypted in ${cipher}"
  dybatpho::dry_run -- rm -f -- "${previous}"
}

#######################################
# @description Turn a live file that links to its plaintext source into a copy
# @arg $1 string Plaintext path
# @arg $2 string Source path chezmoi kept for it, may be empty
# @note In `mode: symlink` a plain source is applied as a link to itself;
#   retiring that source would leave the live file dangling until the next
#   `chezmoi apply`, and an encrypted source is applied as a copy anyway.
#######################################
function dycrypt::adopt_link {
  local plain previous
  dybatpho::expect_args plain previous -- "$@"
  [[ -n "${previous}" && -L "${plain}" ]] || return 0
  local target source
  target="$(realpath -- "${plain}" 2> /dev/null)" || return 0
  source="$(realpath -- "${previous}" 2> /dev/null)" || return 0
  [[ "${target}" == "${source}" ]] || return 0
  dybatpho::info "Replace the link ${plain} with a copy of ${previous}"
  # The link goes first: cp would write through it onto the source itself.
  { dybatpho::dry_run -- rm -f -- "${plain}" && dybatpho::dry_run -- cp -- "${previous}" "${plain}"; } \
    || dybatpho::die "Cannot replace the link ${plain} with a copy"
}

#######################################
# @description Encrypt one named file, and retire the plaintext source chezmoi
#   kept for it in the target layout
# @arg $1 string Identity type
# @arg $2 string File name
# @arg $3 string Folder of the plaintext, or `data` for the secrets data store
# @arg $4 string Attributes of the chezmoi source file, separated by `,`
# @arg $5 string Re-encrypt even when the ciphertext is up to date
# @arg $6 string Remove the plaintext once it is encrypted
# @note The previous source is looked up before the ciphertext is written:
#   right after, chezmoi sees two sources and answers nothing until one goes.
#######################################
function dycrypt::encrypt_file {
  local identity filename folder attributes force remove
  dybatpho::expect_args identity filename folder attributes force remove -- "$@"

  local plain cipher previous=""
  dycrypt::resolve_paths plain cipher "${identity}" "${filename}" "${folder}" "${attributes}"
  [[ "${folder}" == "data" ]] || dycrypt::managed_source previous "${plain}"
  # Already encrypted under another name: update that source rather than add
  # a second one next to it.
  if [[ -n "${previous}" ]] && dycrypt::is_encrypted_source "${previous}"; then
    cipher="${previous}"
  fi
  # Chained by hand: callers run this where bash suspends `set -e`.
  dycrypt::adopt_link "${plain}" "${previous}" \
    && dycrypt::encrypt "${identity}" "${plain}" "${cipher}" "${force}" "${remove}" \
    && dycrypt::retire_source "${previous}" "${cipher}"
}

#######################################
# @description Decrypt a ciphertext back into its plaintext
# @arg $1 string Identity type
# @arg $2 string Ciphertext path
# @arg $3 string Plaintext path
# @arg $4 string Decrypt even when the plaintext already matches
# @note The plaintext is written with `umask 077`: it is a secret in the clear,
#   and it outlives this process.
#######################################
function dycrypt::decrypt {
  local identity cipher plain force
  dybatpho::expect_args identity cipher plain force -- "$@"
  dycrypt::check_prerequisites

  local key
  dycrypt::identity_key key "${identity}"
  dybatpho::is file "${cipher}" || dybatpho::die "Input ${cipher} is not a file"

  if dybatpho::is false "${force}" && dycrypt::is_up_to_date "${plain}" "${cipher}" "${key}"; then
    dybatpho::debug "Output file ${plain} is up to date"
    return 0
  fi
  dybatpho::info "Decrypt ${cipher} to ${plain}"
  dycrypt::ensure_parent "${plain}"
  (
    umask 077
    # umask covers a new file only; age keeps the mode of one it overwrites,
    # so close that one first, keeping its owner bits (an executable stays so).
    if dybatpho::is file "${plain}"; then
      dybatpho::dry_run -- chmod go= -- "${plain}"
    fi
    dybatpho::dry_run -- age -d -i "${key}" -o "${plain}" "${cipher}"
  )
}
