#!/usr/bin/env bats
# @file secrets_schema.bats
# @brief Validate the decrypted secrets against the shape the templates read
# @description
#   Checks each plain `secrets/data/<identity>/<area>.yaml` against
#   `schemas/secrets/<area>.schema.yaml` with `ys` (yaml-schema). It never
#   decrypts: a file you have not decrypted is skipped. The whole file is
#   skipped unless `DOTFILES_CHECK_SECRETS=1`, which only `test.sh --secrets`
#   sets, so `--all` and `--changed` never read a secret. A failure names the
#   file and the command to see why, and prints nothing `ys` said: its
#   messages may quote the value at fault.

setup_file() {
  [[ "${DOTFILES_CHECK_SECRETS-}" == 1 ]] || skip "reads secrets: run it with scripts/test.sh --secrets"
  command -v ys > /dev/null || skip "ys not found: install it with cargo install yaml-schema"
}

setup() {
  ROOT="$(realpath "${BATS_TEST_DIRNAME}/../..")"
}

# @description Validate one decrypted secrets file, or skip when it is not there.
# @arg $1 string Identity, the folder under secrets/data
# @arg $2 string Area, the name of the file and of its schema
_validate() {
  local schema="schemas/secrets/${2}.schema.yaml" yaml="secrets/data/${1}/${2}.yaml"
  [[ -f "${ROOT}/${schema}" ]] || {
    echo "schema not found: ${schema}"
    return 1
  }
  [[ -f "${ROOT}/${yaml}" ]] || skip "not decrypted: ${yaml}"
  ys -f "${ROOT}/${schema}" "${ROOT}/${yaml}" &> /dev/null && return 0
  echo "${yaml} does not match ${schema}; see why with:"
  echo "  ys -f ${schema} ${yaml}"
  return 1
}

# ---------------------------------------------------------------------------
# personal
# ---------------------------------------------------------------------------

@test "secrets/personal/docker.yaml conforms to schema" {
  _validate personal docker
}

@test "secrets/personal/git.yaml conforms to schema" {
  _validate personal git
}

@test "secrets/personal/jira.yaml conforms to schema" {
  _validate personal jira
}

@test "secrets/personal/mc.yaml conforms to schema" {
  _validate personal mc
}

@test "secrets/personal/rbw.yaml conforms to schema" {
  _validate personal rbw
}

@test "secrets/personal/ssh.yaml conforms to schema" {
  _validate personal ssh
}

# ---------------------------------------------------------------------------
# enterprise_TCV
# ---------------------------------------------------------------------------

@test "secrets/enterprise_TCV/docker.yaml conforms to schema" {
  _validate enterprise_TCV docker
}

@test "secrets/enterprise_TCV/git.yaml conforms to schema" {
  _validate enterprise_TCV git
}

@test "secrets/enterprise_TCV/hosts.yaml conforms to schema" {
  _validate enterprise_TCV hosts
}

@test "secrets/enterprise_TCV/jira.yaml conforms to schema" {
  _validate enterprise_TCV jira
}

@test "secrets/enterprise_TCV/mc.yaml conforms to schema" {
  _validate enterprise_TCV mc
}

@test "secrets/enterprise_TCV/rbw.yaml conforms to schema" {
  _validate enterprise_TCV rbw
}

@test "secrets/enterprise_TCV/ssh.yaml conforms to schema" {
  _validate enterprise_TCV ssh
}
