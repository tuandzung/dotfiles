#!/usr/bin/env bats
# @file dycrypt.bats
# @brief Tests for scripts/lib/dycrypt.sh
# @description Every key here is a throwaway one made by `age-keygen` under a
# temporary `HOME`, and `chezmoi` is a stub answering `source-path` from a map,
# so no test reads a real identity or the real source state.

setup() {
  local scripts
  scripts="$(realpath "${BATS_TEST_DIRNAME}/..")"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/dybatpho/init.sh
  . "${scripts}/lib/dybatpho/init.sh"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/chezmoi_attrs.sh
  . "${scripts}/lib/chezmoi_attrs.sh"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/dycrypt.sh
  . "${scripts}/lib/dycrypt.sh"

  export HOME="${BATS_TEST_TMPDIR}/home"
  DYCRYPT_DOTFILES_DIR="${BATS_TEST_TMPDIR}/dotfiles"
  SRC="${DYCRYPT_DOTFILES_DIR}/home"
  mkdir -p "${HOME}/.config/chezmoi" "${SRC}"

  export STUB_MAP="${BATS_TEST_TMPDIR}/chezmoi.map"
  printf '%s\t%s\n' "${HOME}" "${SRC}" > "${STUB_MAP}"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/chezmoi" << 'EOF'
#!/usr/bin/env bash
[[ "$1" == "source-path" ]] || exit 2
while IFS=$'\t' read -r target source; do
  if [[ "${target}" == "$2" ]]; then
    printf '%s\n' "${source}"
    exit 0
  fi
done < "${STUB_MAP}"
echo "chezmoi: $2: not managed" >&2
exit 1
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/chezmoi"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

# Map a target to the source the stub reports for it.
_manage() {
  printf '%s\t%s\n' "$1" "$2" >> "${STUB_MAP}"
}

# Make a throwaway key for an identity, named as `.chezmoi.yaml.tmpl` names them.
_key() {
  age-keygen -o "${HOME}/.config/chezmoi/$1" 2> /dev/null
  chmod 600 "${HOME}/.config/chezmoi/$1"
}

@test "validate_identity accepts an enterprise identity and rejects a path" {
  run dycrypt::validate_identity "enterprise_TCV"
  [ "${status}" -eq 0 ]
  run dycrypt::validate_identity "../personal"
  [ "${status}" -eq 1 ]
}

@test "identity_key reads the key without a .key suffix" {
  _key personal
  local key
  dycrypt::identity_key key personal
  [ "${key}" = "${HOME}/.config/chezmoi/personal" ]
}

@test "identity_key dies when the identity has no key" {
  run dycrypt::identity_key key work
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"No age identity for 'work'"* ]]
}

@test "data layout puts the ciphertext next to the plaintext" {
  local plain cipher
  dycrypt::resolve_paths plain cipher personal "jira.yaml" data ""
  [ "${plain}" = "${DYCRYPT_DOTFILES_DIR}/secrets/data/personal/jira.yaml" ]
  [ "${cipher}" = "${plain}.age" ]
}

@test "target layout uses the source folder chezmoi reports" {
  _manage "${HOME}/.config/zen/profiles/work" "${SRC}/dot_config/zen/profiles/work"
  local plain cipher
  dycrypt::resolve_paths plain cipher personal "places.sqlite" "${HOME}/.config/zen/profiles/work" "create"
  [ "${plain}" = "${HOME}/.config/zen/profiles/work/places.sqlite" ]
  [ "${cipher}" = "${SRC}/dot_config/zen/profiles/work/create_encrypted_places.sqlite.age" ]
}

@test "target layout spells only the folders chezmoi does not manage yet" {
  _manage "${HOME}/.config/zen/profiles/work" "${SRC}/dot_config/zen/profiles/work"
  local plain cipher
  dycrypt::resolve_paths plain cipher personal ".metadata-v2" \
    "${HOME}/.config/zen/profiles/work/storage/new" "create"
  [ "${cipher}" = "${SRC}/dot_config/zen/profiles/work/storage/new/create_encrypted_private_dot_metadata-v2.age" ]
}

@test "target layout dies when chezmoi cannot resolve HOME" {
  : > "${STUB_MAP}"
  run dycrypt::resolve_paths plain cipher personal "places.sqlite" "${HOME}/.config/zen" "create"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"cannot resolve the source folder"* ]]
}

@test "encrypt_file encrypts, round-trips and retires the plaintext source" {
  _key personal
  local folder="${HOME}/.config/zen/profiles/work"
  mkdir -p "${folder}" "${SRC}/dot_config/zen/profiles/work"
  printf 'bookmarks' > "${folder}/places.sqlite"
  printf 'bookmarks' > "${SRC}/dot_config/zen/profiles/work/create_places.sqlite"
  _manage "${folder}" "${SRC}/dot_config/zen/profiles/work"
  _manage "${folder}/places.sqlite" "${SRC}/dot_config/zen/profiles/work/create_places.sqlite"

  dycrypt::encrypt_file personal "places.sqlite" "${folder}" "create" false false

  local cipher="${SRC}/dot_config/zen/profiles/work/create_encrypted_places.sqlite.age"
  [ -f "${cipher}" ]
  [ ! -e "${SRC}/dot_config/zen/profiles/work/create_places.sqlite" ]
  [ -f "${folder}/places.sqlite" ]
  [ "$(age -d -i "${HOME}/.config/chezmoi/personal" "${cipher}")" = "bookmarks" ]
}

@test "a failed age keeps the plaintext source and fails, even under if !" {
  _key personal
  local real_age
  real_age="$(command -v age)"
  cat > "${BATS_TEST_TMPDIR}/bin/age" << EOF
#!/usr/bin/env bash
[[ "\$1" == "-e" ]] && exit 1
exec "${real_age}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/age"
  local folder="${HOME}/.config/app"
  mkdir -p "${folder}" "${SRC}/dot_config/app"
  printf 'x' > "${folder}/db.sqlite"
  printf 'x' > "${SRC}/dot_config/app/create_db.sqlite"
  _manage "${folder}" "${SRC}/dot_config/app"
  _manage "${folder}/db.sqlite" "${SRC}/dot_config/app/create_db.sqlite"

  # The callers run each file this way, where bash suspends `set -e`.
  local failed=0
  if ! (dycrypt::encrypt_file personal "db.sqlite" "${folder}" "create" false true); then
    failed=1
  fi

  [ "${failed}" -eq 1 ]
  [ -f "${SRC}/dot_config/app/create_db.sqlite" ]
  [ -f "${folder}/db.sqlite" ]
  [ ! -e "${SRC}/dot_config/app/create_encrypted_db.sqlite.age" ]
  [ ! -e "${SRC}/dot_config/app/.create_encrypted_db.sqlite.age.tmp" ]
}

@test "a ciphertext that does not decrypt back keeps every file, whatever DRY_RUN says" {
  _key personal
  # Exits 0 but writes garbage, and `dybatpho::dry_run` runs it for real:
  # DYBATPHO_DRY_RUN wins over DRY_RUN, so the check must not trust DRY_RUN.
  cat > "${BATS_TEST_TMPDIR}/bin/age" << 'EOF'
#!/usr/bin/env bash
[[ "$1" == "-e" ]] || exit 1
printf 'garbage' > "$6"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/age"
  local folder="${HOME}/.config/app"
  mkdir -p "${folder}" "${SRC}/dot_config/app"
  printf 'x' > "${folder}/db.sqlite"
  printf 'x' > "${SRC}/dot_config/app/create_db.sqlite"
  printf 'old' > "${SRC}/dot_config/app/create_encrypted_db.sqlite.age"
  _manage "${folder}" "${SRC}/dot_config/app"
  _manage "${folder}/db.sqlite" "${SRC}/dot_config/app/create_db.sqlite"

  local failed=0
  if ! (DYBATPHO_DRY_RUN=false DRY_RUN=true dycrypt::encrypt_file personal "db.sqlite" "${folder}" \
    "create" false true); then
    failed=1
  fi

  [ "${failed}" -eq 1 ]
  [ -f "${folder}/db.sqlite" ]
  [ -f "${SRC}/dot_config/app/create_db.sqlite" ]
  [ "$(cat "${SRC}/dot_config/app/create_encrypted_db.sqlite.age")" = "old" ]
  [ ! -e "${SRC}/dot_config/app/.create_encrypted_db.sqlite.age.tmp" ]
}

@test "retire_source refuses a source under a linked folder leading outside" {
  mkdir -p "${BATS_TEST_TMPDIR}/outside"
  printf 'keep' > "${BATS_TEST_TMPDIR}/outside/create_db.sqlite"
  ln -s "${BATS_TEST_TMPDIR}/outside" "${SRC}/linked"
  run dycrypt::retire_source "${SRC}/linked/create_db.sqlite" "${SRC}/linked/create_encrypted_db.sqlite.age"
  [ "${status}" -eq 1 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/outside/create_db.sqlite")" = "keep" ]
}

@test "a plain source named .age is replaced by a real encrypted one" {
  _key personal
  local folder="${HOME}/.config/app"
  mkdir -p "${folder}" "${SRC}/dot_config/app"
  printf 'tok' > "${folder}/token.age"
  printf 'tok' > "${SRC}/dot_config/app/token.age"
  _manage "${folder}" "${SRC}/dot_config/app"
  _manage "${folder}/token.age" "${SRC}/dot_config/app/token.age"

  dycrypt::encrypt_file personal "token.age" "${folder}" "" false false

  [ ! -e "${SRC}/dot_config/app/token.age" ]
  [ "$(age -d -i "${HOME}/.config/chezmoi/personal" "${SRC}/dot_config/app/encrypted_token.age.age")" = "tok" ]
}

@test "retire_source refuses a source that is a link, and what it points at survives" {
  printf 'other' > "${SRC}/other"
  ln -s "${SRC}/other" "${SRC}/create_db.sqlite"
  run dycrypt::retire_source "${SRC}/create_db.sqlite" "${SRC}/create_encrypted_db.sqlite.age"
  [ "${status}" -eq 1 ]
  [ -L "${SRC}/create_db.sqlite" ]
  [ "$(cat "${SRC}/other")" = "other" ]
}

@test "encrypt_file updates an encrypted source of another name instead of adding one" {
  _key personal
  local folder="${HOME}/.config/app"
  mkdir -p "${folder}" "${SRC}/dot_config/app"
  printf 'new' > "${folder}/db.sqlite"
  printf 'old' > "${SRC}/dot_config/app/encrypted_db.sqlite.age"
  _manage "${folder}" "${SRC}/dot_config/app"
  _manage "${folder}/db.sqlite" "${SRC}/dot_config/app/encrypted_db.sqlite.age"

  dycrypt::encrypt_file personal "db.sqlite" "${folder}" "create" false false

  [ ! -e "${SRC}/dot_config/app/create_encrypted_db.sqlite.age" ]
  [ "$(age -d -i "${HOME}/.config/chezmoi/personal" "${SRC}/dot_config/app/encrypted_db.sqlite.age")" = "new" ]
}

@test "encrypt_file in dry run writes and removes nothing" {
  _key personal
  local folder="${HOME}/.config/app"
  mkdir -p "${folder}" "${SRC}/dot_config/app"
  printf 'x' > "${folder}/db.sqlite"
  printf 'x' > "${SRC}/dot_config/app/create_db.sqlite"
  _manage "${folder}" "${SRC}/dot_config/app"
  _manage "${folder}/db.sqlite" "${SRC}/dot_config/app/create_db.sqlite"

  DRY_RUN=true dycrypt::encrypt_file personal "db.sqlite" "${folder}" "create" false false

  [ ! -e "${SRC}/dot_config/app/create_encrypted_db.sqlite.age" ]
  [ -f "${SRC}/dot_config/app/create_db.sqlite" ]
}

@test "retire_source keeps a file outside the repository and fails" {
  local outside="${BATS_TEST_TMPDIR}/outside"
  : > "${outside}"
  run dycrypt::retire_source "${outside}" "${SRC}/x.age"
  [ "${status}" -eq 1 ]
  [ -f "${outside}" ]
}

@test "encrypt_file turns a live link to the retired source into a copy" {
  _key personal
  local folder="${HOME}/.config/app"
  mkdir -p "${folder}" "${SRC}/dot_config/app"
  printf 'conf' > "${SRC}/dot_config/app/settings"
  ln -s "${SRC}/dot_config/app/settings" "${folder}/settings"
  _manage "${folder}" "${SRC}/dot_config/app"
  _manage "${folder}/settings" "${SRC}/dot_config/app/settings"

  dycrypt::encrypt_file personal "settings" "${folder}" "" false false

  [ ! -L "${folder}/settings" ]
  [ "$(cat "${folder}/settings")" = "conf" ]
  [ ! -e "${SRC}/dot_config/app/settings" ]
  [ -f "${SRC}/dot_config/app/encrypted_settings.age" ]
}

@test "a file name cannot leave its folder" {
  run dycrypt::resolve_paths plain cipher personal "../other/jira.yaml" data ""
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"must stay inside its folder"* ]]
}

@test "retire_source keeps an encrypted source and the ciphertext itself" {
  : > "${SRC}/create_encrypted_old.age"
  dycrypt::retire_source "${SRC}/create_encrypted_old.age" "${SRC}/create_encrypted_new.age"
  [ -f "${SRC}/create_encrypted_old.age" ]
  dycrypt::retire_source "${SRC}/create_encrypted_old.age" "${SRC}/create_encrypted_old.age"
  [ -f "${SRC}/create_encrypted_old.age" ]
}

@test "decrypt writes a plaintext closed to group and others" {
  _key personal
  printf 'secret' > "${BATS_TEST_TMPDIR}/plain"
  age -e -a -i "${HOME}/.config/chezmoi/personal" -o "${BATS_TEST_TMPDIR}/plain.age" "${BATS_TEST_TMPDIR}/plain"
  rm "${BATS_TEST_TMPDIR}/plain"

  dycrypt::decrypt personal "${BATS_TEST_TMPDIR}/plain.age" "${BATS_TEST_TMPDIR}/plain" false

  [ "$(cat "${BATS_TEST_TMPDIR}/plain")" = "secret" ]
  [ "$(stat -c '%a' "${BATS_TEST_TMPDIR}/plain" 2> /dev/null || stat -f '%Lp' "${BATS_TEST_TMPDIR}/plain")" = "600" ]
}
