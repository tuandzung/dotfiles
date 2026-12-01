#!/usr/bin/env bats
# @file mozilla_profile.bats
# @brief Tests for scripts/lib/mozilla_profile.sh
# @description `chezmoi` and `pgrep` are stubs that log their arguments, and
# `dycrypt::encrypt_file` is replaced by a function doing the same, so no test
# touches a real profile, the real source state or a real key.

setup() {
  local scripts
  scripts="$(realpath "${BATS_TEST_DIRNAME}/..")"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/dybatpho/init.sh
  . "${scripts}/lib/dybatpho/init.sh"
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=../lib/mozilla_profile.sh
  . "${scripts}/lib/mozilla_profile.sh"

  MOZILLA_APP_NAME="zen"
  MOZILLA_PROCESS="/opt/zen/zen"
  MOZILLA_PROFILE_ROOT="${BATS_TEST_TMPDIR}/profiles"
  MOZILLA_TEMPLATE_ROOT="${BATS_TEST_TMPDIR}/prefs"
  MOZILLA_PROFILES=(personal enterprise_TCV)
  mkdir -p "${MOZILLA_PROFILE_ROOT}/personal" "${MOZILLA_PROFILE_ROOT}/enterprise_TCV" "${MOZILLA_TEMPLATE_ROOT}"

  export STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  : > "${STUB_LOG}"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/chezmoi" << 'EOF'
#!/usr/bin/env bash
echo "chezmoi $*" >> "${STUB_LOG}"
exit "${CHEZMOI_RC:-0}"
EOF
  cat > "${BATS_TEST_TMPDIR}/bin/pgrep" << 'EOF'
#!/usr/bin/env bash
[[ -f "${STUB_LOG%/*}/pgrep.rc" ]] && exit "$(< "${STUB_LOG%/*}/pgrep.rc")"
exit 1
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/chezmoi" "${BATS_TEST_TMPDIR}/bin/pgrep"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

# Stand-in for the encryption, logging what it was asked to do.
dycrypt::encrypt_file() {
  echo "encrypt $1 $2 $3 $4" >> "${STUB_LOG}"
  [[ "$2" != "broken.sqlite" ]]
}

@test "validate_profile accepts every profile, or none, and rejects another" {
  run mozilla_profile::validate_profile ""
  [ "${status}" -eq 0 ]
  run mozilla_profile::validate_profile "enterprise_TCV"
  [ "${status}" -eq 0 ]
  run mozilla_profile::validate_profile "public"
  [ "${status}" -eq 1 ]
}

@test "extract_prefs writes the matches in pattern order" {
  printf 'user_pref("b", 2);\nuser_pref("a", 1);\nuser_pref("c", 3);\n' > "${BATS_TEST_TMPDIR}/prefs.js"
  mozilla_profile::extract_prefs "${BATS_TEST_TMPDIR}/out.js" "${BATS_TEST_TMPDIR}/prefs.js" '"a"' '"b"'
  [ "$(cat "${BATS_TEST_TMPDIR}/out.js")" = $'user_pref("a", 1);\nuser_pref("b", 2);' ]
}

@test "extract_prefs keeps the template when nothing matches" {
  printf 'user_pref("z", 0);\n' > "${BATS_TEST_TMPDIR}/prefs.js"
  printf 'kept\n' > "${BATS_TEST_TMPDIR}/out.js"
  mozilla_profile::extract_prefs "${BATS_TEST_TMPDIR}/out.js" "${BATS_TEST_TMPDIR}/prefs.js" '"a"'
  [ "$(cat "${BATS_TEST_TMPDIR}/out.js")" = "kept" ]
}

@test "add expands globs, skips missing files and adds with --create" {
  local dir="${MOZILLA_PROFILE_ROOT}/enterprise_TCV"
  : > "${dir}/extensions.json"
  : > "${dir}/extension-preferences.json"
  mozilla_profile::add "${dir}" "extension*.json" "missing.json"
  [ "$(cat "${STUB_LOG}")" = "chezmoi add --create ${dir}/extension-preferences.json ${dir}/extensions.json" ]
}

@test "add_tree adds a folder without --create" {
  local dir="${MOZILLA_PROFILE_ROOT}/enterprise_TCV"
  mkdir -p "${dir}/extensions"
  mozilla_profile::add_tree "${dir}" "extensions"
  [ "$(cat "${STUB_LOG}")" = "chezmoi add ${dir}/extensions" ]
}

@test "a failed chezmoi add is counted" {
  local dir="${MOZILLA_PROFILE_ROOT}/enterprise_TCV"
  : > "${dir}/addons.json"
  CHEZMOI_RC=1 mozilla_profile::add "${dir}" "addons.json"
  [ "${MOZILLA_FAILED_STORES}" -eq 1 ]
}

@test "store encrypts with the identity of the profile and skips missing files" {
  local dir="${MOZILLA_PROFILE_ROOT}/enterprise_TCV"
  : > "${dir}/places.sqlite"
  mozilla_profile::store enterprise_TCV "${dir}" "places.sqlite" "cookies.sqlite"
  [ "$(cat "${STUB_LOG}")" = "encrypt enterprise_TCV places.sqlite ${dir} create" ]
  [ "${MOZILLA_FAILED_STORES}" -eq 0 ]
}

@test "store counts a file it cannot encrypt and carries on" {
  local dir="${MOZILLA_PROFILE_ROOT}/personal"
  : > "${dir}/broken.sqlite"
  : > "${dir}/places.sqlite"
  mozilla_profile::store personal "${dir}" "broken.sqlite" "places.sqlite"
  [ "${MOZILLA_FAILED_STORES}" -eq 1 ]
  grep -q "encrypt personal places.sqlite" "${STUB_LOG}"
}

@test "store_tree encrypts only the files the predicates select" {
  local root="${MOZILLA_PROFILE_ROOT}/enterprise_TCV/storage/default"
  mkdir -p "${root}/moz-extension+++a/idb" "${root}/https+++example.com"
  : > "${root}/moz-extension+++a/idb/data.sqlite"
  : > "${root}/https+++example.com/cache"
  mozilla_profile::store_tree enterprise_TCV "${root}" -path "*/moz-extension+++*"
  [ "$(cat "${STUB_LOG}")" = "encrypt enterprise_TCV data.sqlite ${root}/moz-extension+++a/idb create" ]
}

@test "run stops while the application is running" {
  # dyshellint disable=SC2329 called through mozilla_profile::run
  _update() { echo "updated $1" >> "${STUB_LOG}"; }
  echo 0 > "${BATS_TEST_TMPDIR}/pgrep.rc"
  run mozilla_profile::run _update
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"zen is running"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "run stops when pgrep itself fails" {
  echo 2 > "${BATS_TEST_TMPDIR}/pgrep.rc"
  run mozilla_profile::run true
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Cannot tell whether zen is running"* ]]
}

@test "store_tree counts a folder find cannot read" {
  local root="${MOZILLA_PROFILE_ROOT}/enterprise_TCV/storage/default"
  mkdir -p "${root}/moz-extension+++a/locked" "${root}/moz-extension+++b"
  : > "${root}/moz-extension+++b/data.sqlite"
  chmod 000 "${root}/moz-extension+++a/locked"
  mozilla_profile::store_tree enterprise_TCV "${root}" -path "*/moz-extension+++*"
  chmod 700 "${root}/moz-extension+++a/locked"
  [ "${MOZILLA_FAILED_STORES}" -eq 1 ]
  grep -q "encrypt enterprise_TCV data.sqlite" "${STUB_LOG}"
}

@test "run refuses an empty process name, which would match everything" {
  MOZILLA_PROCESS=""
  run mozilla_profile::run true
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"MOZILLA_PROCESS is not set"* ]]
}

@test "run updates only the selected profile" {
  # dyshellint disable=SC2329 called through mozilla_profile::run
  _update() { echo "updated $1" >> "${STUB_LOG}"; }
  PROFILE="enterprise_TCV"
  mozilla_profile::run _update
  [ "$(cat "${STUB_LOG}")" = "updated enterprise_TCV" ]
}

@test "run fails when a path could not be stored" {
  # dyshellint disable=SC2329 called through mozilla_profile::run
  _update() { MOZILLA_FAILED_STORES=$((MOZILLA_FAILED_STORES + 1)); }
  run mozilla_profile::run _update
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"could not be stored"* ]]
}
