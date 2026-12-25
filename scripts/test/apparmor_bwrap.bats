#!/usr/bin/env bats
# @file apparmor_bwrap.bats
# @brief Tests for the AppArmor profile that lets agent sandboxes start
# @description
#   Renders the bwrap profile, the script that loads it and the ignore list of
#   the root/ source for a given OS. Nothing is loaded into the kernel.

bats_require_minimum_version 1.5.0

setup() {
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  ROOT="$(realpath "${BATS_TEST_DIRNAME}/../../root")"
  PROFILES="${ROOT}/etc/apparmor.d"
  LOADER=".chezmoiscripts/run_onchange_after_01-load-apparmor.sh.tmpl"
}

# render <osid> <file below root/>
render() {
  chezmoi execute-template --source "${ROOT}" --file "${ROOT}/$2" \
    --override-data "{\"osid\": \"$1\", \"browser\": \"ZEN\", \"windowManager\": \"NIRI\", \"isHeadless\": false}"
}

@test "apparmor: the bwrap profile compiles and allows user namespaces" {
  command -v apparmor_parser > /dev/null || skip "apparmor_parser is not installed"
  render linux-ubuntu etc/apparmor.d/bwrap.tmpl > "${BATS_TEST_TMPDIR}/bwrap"
  grep -qx 'profile bwrap /usr/bin/bwrap flags=(unconfined) {' "${BATS_TEST_TMPDIR}/bwrap"
  grep -qx '  userns,' "${BATS_TEST_TMPDIR}/bwrap"
  run apparmor_parser -Q -K "${BATS_TEST_TMPDIR}/bwrap"
  [ "${status}" -eq 0 ]
}

# A plain file would be applied as a symlink into this user-writable tree, and
# so would the notes claude-mem leaves in any directory.
@test "apparmor: every profile is a template, so root gets its own copy" {
  local plain ignored
  plain="$(find "${PROFILES}" -type f ! -name '*.tmpl' ! -name 'symlink_*' ! -name CLAUDE.local.md)"
  [ -z "${plain}" ]
  ignored="$(render linux-ubuntu .chezmoiignore.tmpl)"
  grep -qxF '**/CLAUDE.local.md' <<< "${ignored}"
  [ -f "${PROFILES}/bwrap.tmpl" ]
}

@test "apparmor: Ubuntu's profile of the same name is disabled" {
  [ "$(< "${PROFILES}/disable/symlink_bwrap-userns-restrict")" = "/etc/apparmor.d/bwrap-userns-restrict" ]
}

# In the other order, a profile that fails to load leaves bwrap with none.
@test "apparmor: the loader loads our profile before it removes Ubuntu's" {
  local script load remove
  script="$(render linux-ubuntu "${LOADER}")"
  bash -n <<< "${script}"
  load="$(grep -nxF '  apparmor_parser -r /etc/apparmor.d/bwrap' <<< "${script}" | cut -d: -f1)"
  remove="$(grep -nF "printf '%s' unpriv_bwrap >" <<< "${script}" | cut -d: -f1)"
  [ -n "${load}" ]
  [ -n "${remove}" ]
  [ "${load}" -lt "${remove}" ]
  run ! grep -E '^ *apparmor_parser -R' <<< "${script}"
}

@test "apparmor: only Ubuntu gets the profile and the loader" {
  local script ignored
  script="$(render linux-arch "${LOADER}")"
  [ -z "${script}" ]
  ignored="$(render linux-arch .chezmoiignore.tmpl)"
  grep -qx 'etc/apparmor.d' <<< "${ignored}"
  ignored="$(render linux-ubuntu .chezmoiignore.tmpl)"
  run ! grep -qx 'etc/apparmor.d' <<< "${ignored}"
}
