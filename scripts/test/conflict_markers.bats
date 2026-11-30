#!/usr/bin/env bats
# @file conflict_markers.bats
# @brief Tests for home/dot_config/git/scripts/executable_conflict_markers.sh.tmpl
# @description
#   Runs the rendered hook by hand in a throwaway repository with staged
#   content, the way git's `pre-commit` event calls it, and checks what it
#   lets through.

setup_file() {
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  command -v chezmoi > /dev/null || skip "chezmoi is not installed"
  local root
  root="$(realpath "${BATS_TEST_DIRNAME}/../..")"
  HOOK="${BATS_FILE_TMPDIR}/conflict_markers.sh"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/dot_config/git/scripts/executable_conflict_markers.sh.tmpl" > "${HOOK}"
  # Only this hook's entries leave the rendered config: the test never prints it.
  HOOKS="${BATS_FILE_TMPDIR}/hooks"
  chezmoi execute-template --source "${root}" \
    --file "${root}/home/dot_config/git/config.tmpl" > "${BATS_FILE_TMPDIR}/config"
  git config --file "${BATS_FILE_TMPDIR}/config" \
    --get-regexp '^hook\.conflict-markers\.' > "${HOOKS}" || true
  export HOOK HOOKS
}

# @description Commit for real, with this hook's entries from the rendered git
# config and its script under a throwaway HOME.
setup_hooks() {
  local version
  version="$(git version | cut -d' ' -f3)"
  [[ "$(printf '%s\n' 2.54 "${version}" | sort -V | head -n1)" == 2.54 ]] \
    || skip "git ${version} predates hooks from config"
  export HOME="${BATS_TEST_TMPDIR}/home"
  export GIT_CONFIG_GLOBAL="${HOME}/.gitconfig"
  mkdir -p "${HOME}/.config/git/scripts"
  install -m 755 "${HOOK}" "${HOME}/.config/git/scripts/conflict_markers.sh"
  local key value
  while read -r key value; do
    git config --global --add "${key}" "${value}"
  done < "${HOOKS}"
}

setup() {
  export GIT_CONFIG_GLOBAL="${BATS_TEST_TMPDIR}/gitconfig" GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  REPO="${BATS_TEST_TMPDIR}/repo"
  git init -q -b main "${REPO}"
  cd "${REPO}" || return 1
}

@test "a staged conflict marker is rejected, pointing at its line" {
  printf 'one\n<<<<<<< HEAD\ntwo\n=======\nthree\n>>>>>>> topic\n' > notes.txt
  git add notes.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"notes.txt:2"* ]]
  [[ "${output}" == *"notes.txt:4"* ]]
  [[ "${output}" == *"notes.txt:6"* ]]
}

@test "staged whitespace errors and unstaged markers pass silently" {
  printf 'trailing \n' > clean.txt
  git add clean.txt
  # The marker is only in the work tree: it is not what gets committed.
  printf '<<<<<<< HEAD\n' >> clean.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "a file with conflict-markers=allowed opts out, the others are still checked" {
  mkdir fixtures
  printf 'fixtures/** conflict-markers=allowed\n' > .gitattributes
  printf '<<<<<<< HEAD\n' > fixtures/merge.txt
  git add .gitattributes fixtures/merge.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  printf 'x\n>>>>>>> topic\n' > code.txt
  git add code.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"code.txt:2"* ]]
  [[ "${output}" != *"fixtures/merge.txt"* ]]
}

@test "a path with spaces, colons or accents is named as it is, and can opt out" {
  printf '"ok: café.md" conflict-markers=allowed\n' > .gitattributes
  printf '<<<<<<< HEAD\n' > 'ok: café.md'
  printf '<<<<<<< HEAD\n' > 'bad: café.md'
  git add .gitattributes 'ok: café.md' 'bad: café.md'
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"bad: café.md:1"* ]]
  [[ "${output}" != *"ok: café.md"* ]]
}

@test "without a working dybatpho the commit goes through unchecked, with a warning" {
  # A moved, half checked out or broken library must not block every commit.
  local lib libs="${BATS_TEST_TMPDIR}/lib"
  mkdir -p "${libs}/bare" "${libs}/empty"
  cp "${BATS_TEST_DIRNAME}/../lib/dybatpho/init.sh" "${libs}/bare/init.sh"
  touch "${libs}/empty/init.sh"
  printf '<<<<<<< HEAD\n' > notes.txt
  git add notes.txt
  for lib in gone bare empty; do
    sed "s|\"[^\"]*/scripts/lib/dybatpho/init.sh\"|\"${libs}/${lib}/init.sh\"|" \
      "${HOOK}" > "${BATS_TEST_TMPDIR}/nolib.sh"
    run bash "${BATS_TEST_TMPDIR}/nolib.sh"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"could not load dybatpho"*"skipped"* ]]
    [[ "${output}" != *"command not found"* ]]
  done
}

@test "a project's own LOG_LEVEL and LOG_FILE never reach the hook" {
  printf '<<<<<<< HEAD\n' > notes.txt
  git add notes.txt
  LOG_LEVEL=WARNING LOG_FILE=app.log run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"notes.txt:1"* ]]
  [ ! -e app.log ]
}

@test "a real commit with a staged marker is refused, also with commit -a" {
  setup_hooks
  printf 'one\n' > notes.txt
  git add notes.txt
  git commit -q -m "init"
  printf '<<<<<<< HEAD\n' >> notes.txt
  run git commit -q -a -m "feat: add notes"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"notes.txt:2"* ]]
  git add notes.txt
  run git commit -q -m "feat: add notes"
  [ "${status}" -ne 0 ]
  run git log --format=%s
  [ "${output}" = "init" ]
}

@test "a line that only mentions a conflict marker is not taken for one" {
  # git echoes a line with a whitespace error, here a space before a tab.
  printf ' \tsee: leftover conflict marker\n \tsee:1: leftover conflict marker, then more\n' > ws.txt
  git add ws.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "an opt-out that is not staged does not count" {
  printf '<<<<<<< HEAD\n' > notes.txt
  git add notes.txt
  printf 'notes.txt conflict-markers=allowed\n' > .gitattributes
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"notes.txt:1"* ]]
}

@test "a failing git diff is reported, never read as a clean commit" {
  cd "${BATS_TEST_TMPDIR}" || return 1
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"git diff failed"* ]]
}

@test "a pure rename of a file that already holds a marker passes" {
  # Even where renames are off by default.
  git config --global diff.renames false
  printf 'one\n<<<<<<< HEAD\n' > old.txt
  git add old.txt
  git commit -q --no-verify -m init
  git mv old.txt new.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "a rename that also adds a marker is caught" {
  printf 'one\n' > old.txt
  git add old.txt
  git commit -q --no-verify -m init
  git mv old.txt new.txt
  printf '<<<<<<< HEAD\n' >> new.txt
  git add new.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"new.txt:2"* ]]
}

@test "conflict-marker-size moves the bar: shorter runs are content" {
  printf 'doc.md conflict-marker-size=32\n' > .gitattributes
  printf 'Install\n<<<<<<< not a marker\n=======\n>>>>>>> not a marker\n' > doc.md
  git add .gitattributes doc.md
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "a marker with a CRLF ending or in a file whose mode changed is caught" {
  printf 'one\n' > run.sh
  git add run.sh
  git commit -q --no-verify -m init
  chmod +x run.sh
  printf '<<<<<<< HEAD\n' >> run.sh
  printf 'x\r\n>>>>>>> topic\r\n' > win.txt
  git add run.sh win.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"run.sh:2"* ]]
  [[ "${output}" == *"win.txt:2"* ]]
}

@test "only conflict-markers=allowed opts out, whatever sorts first" {
  cat > .gitattributes << 'ATTR'
a-ok.txt conflict-markers=allowed
b-no.txt conflict-markers=no
c-unset.txt -conflict-markers
d-set.txt conflict-markers
ATTR
  local f
  for f in a-ok.txt b-no.txt c-unset.txt d-set.txt e-allowed.txt; do
    printf '<<<<<<< HEAD\n' > "${f}"
  done
  git add .gitattributes ./*.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"a-ok.txt"* ]]
  [[ "${output}" == *"b-no.txt:1"* ]]
  [[ "${output}" == *"c-unset.txt:1"* ]]
  [[ "${output}" == *"d-set.txt:1"* ]]
  [[ "${output}" == *"e-allowed.txt:1"* ]]
}

@test "a ======= underline or a lone ||||||| line is content, not a conflict" {
  printf 'Install\n=======\n\nRun it.\n' > README.md
  printf 'a ||||||| b\n|||||||\n' > table.txt
  # A longer run is no marker either, so this underline stays content too.
  printf '<<<<<<<<<< heredoc\nSummary\n=======\n' > shell.md
  git add README.md table.txt shell.md
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "a bare marker with a CRLF ending is caught" {
  printf 'x\r\n<<<<<<<\r\n' > win.txt
  git add win.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"win.txt:2"* ]]
}

@test "a file git treats as binary, by -diff or a NUL byte, is still checked" {
  printf '*.lock -diff\n' > .gitattributes
  printf 'a\n<<<<<<< HEAD\n' > deps.lock
  printf 'x\0y\n>>>>>>> topic\n' > blob.dat
  git add .gitattributes deps.lock blob.dat
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"deps.lock:2"* ]]
  [[ "${output}" == *"blob.dat:2"* ]]
}

# @description Branch topic off main, each side changing x.txt; topic also
# brings fixture.txt holding a marker, committed without the hook.
make_conflicting_topic() {
  printf 'base\n' > x.txt
  git add x.txt
  git commit -q --no-verify -m init
  git switch -q -c topic
  printf 'theirs\n' > x.txt
  printf '<<<<<<< from a colleague\n' > fixture.txt
  git add x.txt fixture.txt
  git commit -q --no-verify -m topic
  git switch -q main
  printf 'ours\n' > x.txt
  git commit -q --no-verify -am main
}

@test "finishing a merge checks only what the resolution adds" {
  make_conflicting_topic
  run git merge topic
  [ "${status}" -ne 0 ]
  printf 'resolved\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  printf 'resolved\n>>>>>>> topic\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"x.txt:2"* ]]
  [[ "${output}" != *"fixture.txt"* ]]
}

@test "finishing a cherry-pick checks only what the resolution adds" {
  make_conflicting_topic
  run git cherry-pick topic
  [ "${status}" -ne 0 ]
  printf 'resolved\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "a rejection names the committed opt-out" {
  printf '<<<<<<< HEAD\n' > notes.txt
  git add notes.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *".gitattributes"*"conflict-markers=allowed"* ]]
}

@test "line numbers stay right across the odd corners of a diff" {
  printf 'a' > tail.txt
  git add tail.txt
  git commit -q --no-verify -m init
  # Before the marker: an added "++x" line, which reads as "+++x", and the old
  # last line without a newline, which adds a "\ No newline" line.
  printf 'a\n++x\n<<<<<<< HEAD\n' > tail.txt
  # One added line: the hunk header "@@ -0,0 +1 @@" has no count.
  printf '>>>>>>> topic\n' > one.txt
  git add tail.txt one.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"tail.txt:3"* ]]
  [[ "${output}" == *"one.txt:1"* ]]
}

@test "only the marker lines of a conflict are named, not its content" {
  printf 'one\n<<<<<<< HEAD\ntwo\n<<<<<<<<<< longer run\n=======\nthree\n>>>>>>> topic\n' > notes.txt
  git add notes.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"notes.txt:2"* && "${output}" == *"notes.txt:5"* ]]
  [[ "${output}" == *"notes.txt:7"* ]]
  [[ "${output}" != *"notes.txt:1"* && "${output}" != *"notes.txt:3"* ]]
  [[ "${output}" != *"notes.txt:4"* && "${output}" != *"notes.txt:6"* ]]
}

@test "a file whose name reads like pathspec magic is still checked" {
  printf '<<<<<<< HEAD\n' > ':x.txt'
  git add -- ':(literal):x.txt'
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *":x.txt:1"* ]]
}

@test "context lines in the diff, from config or GIT_DIFF_OPTS, keep line numbers right" {
  printf 'l1\nl2\nl3\nl4\nl5\n' > f.txt
  git add f.txt
  git commit -q --no-verify -m init
  printf 'L1\nl2\nl3\n<<<<<<< HEAD\nl5\n' > f.txt
  git add f.txt
  git config diff.interHunkContext 5
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"f.txt:4"* ]]
  git config --unset diff.interHunkContext
  GIT_DIFF_OPTS=-u2 run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"f.txt:4"* ]]
}

@test "a merge left unresolved is caught even when hunks carry context" {
  printf 'l%s\n' 1 2 3 4 5 6 7 8 9 10 > f.txt
  git add f.txt
  git commit -q --no-verify -m init
  git switch -q -c topic
  sed -i -e 's/^l1$/T1/' -e 's/^l6$/T6/' f.txt
  git commit -q --no-verify -am topic
  git switch -q main
  sed -i 's/^l6$/O6/' f.txt
  git commit -q --no-verify -am main
  git config diff.interHunkContext 4
  run git merge topic
  [ "${status}" -ne 0 ]
  git add f.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"f.txt:6"* ]]
}

@test "a blank context line printed empty still counts" {
  printf 'l1\n\nl3\nl4\n' > f.txt
  git add f.txt
  git commit -q --no-verify -m init
  printf 'L1\n\nl3\n<<<<<<< HEAD\n' > f.txt
  git add f.txt
  git config diff.suppressBlankEmpty true
  GIT_DIFF_OPTS=-u2 run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"f.txt:4"* ]]
}

@test "an unusable TMPDIR does not get in the way" {
  # Outside bats, as git runs it: dybatpho would otherwise use the bats dir.
  printf 'plain\n' > a.txt
  printf '<<<<<<< HEAD\n' > b.txt
  git add a.txt
  run env -u BATS_TEST_TMPDIR -u BATS_FILE_TMPDIR -u BATS_RUN_TMPDIR \
    TMPDIR="${BATS_TEST_TMPDIR}/missing" bash "${HOOK}"
  [ "${status}" -eq 0 ]
  git add b.txt
  run env -u BATS_TEST_TMPDIR -u BATS_FILE_TMPDIR -u BATS_RUN_TMPDIR \
    TMPDIR="${BATS_TEST_TMPDIR}/missing" bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"b.txt:1"* ]]
}

@test "pathspec and POSIX settings in the environment change nothing" {
  printf '<<<<<<< HEAD\n' > notes.txt
  git add notes.txt
  local setting
  for setting in GIT_GLOB_PATHSPECS=1 GIT_ICASE_PATHSPECS=1 POSIXLY_CORRECT=1; do
    run env "${setting}" bash "${HOOK}"
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"notes.txt:1"* ]]
  done
}

@test "finishing a merge where our side renamed the file checks only the resolution" {
  printf 'base\n' > x.txt
  printf 'one\n' > a.txt
  git add x.txt a.txt
  git commit -q --no-verify -m init
  git switch -q -c topic
  printf 'theirs\n' > x.txt
  printf '>>>>>>> a fixture line\n' >> a.txt
  git commit -q --no-verify -am topic
  git switch -q main
  git mv a.txt moved.txt
  printf 'ours\n' > x.txt
  git commit -q --no-verify -am main
  run git merge topic
  [ "${status}" -ne 0 ]
  printf 'resolved\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "finishing a revert does not blame the lines it brings back" {
  printf 'base\n' > x.txt
  printf '<<<<<<< fixture\n' > fixture.txt
  git add x.txt fixture.txt
  git commit -q --no-verify -m init
  git rm -q fixture.txt
  printf 'one\n' > x.txt
  git commit -q --no-verify -am "drop the fixture"
  printf 'two\n' > x.txt
  git commit -q --no-verify -am "edit again"
  run git revert --no-edit HEAD~1
  [ "${status}" -ne 0 ]
  printf 'resolved\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "committing at a rebase stop checks only the resolution" {
  make_conflicting_topic
  git switch -q topic
  run git rebase main
  [ "${status}" -ne 0 ]
  printf 'resolved\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "conflict-marker-size=0 means the default of 7, as in git" {
  printf 'zero.txt conflict-marker-size=0\n' > .gitattributes
  printf 'a\n\n  indented\n' > zero.txt
  git add .gitattributes zero.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  printf '<<<<<<< HEAD\n' >> zero.txt
  git add zero.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"zero.txt:4"* ]]
}

@test "colour, an external diff and a textconv driver cannot hide a marker" {
  git config color.diff always
  git config diff.external false
  git config diff.hide.textconv rev
  printf 'notes.txt diff=hide\n' > .gitattributes
  printf 'one\n<<<<<<< HEAD\ntwo\n||||||| base\n=======\n>>>>>>> topic\n' > notes.txt
  git add .gitattributes notes.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"notes.txt:2"* && "${output}" == *"notes.txt:4"* ]]
}

@test "a renamed fixture that drops a marker passes, and the next file is still read" {
  printf 'line %s\n' 1 2 3 4 5 6 7 8 9 10 > fx.txt
  printf '<<<<<<< a\n=======\n>>>>>>> b\n' >> fx.txt
  git add fx.txt
  git commit -q --no-verify -m init
  git mv fx.txt a.txt
  sed -i '/^>>>>>>> b$/d' a.txt
  printf '<<<<<<< HEAD\n' > z.txt
  git add a.txt z.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"z.txt:1"* ]]
  [[ "${output}" != *"a.txt"* ]]
}

@test "a merge left unresolved in an oddly named, resized file is caught" {
  printf '* conflict-marker-size=9\n' > .gitattributes
  printf 'base\n' > ':x.txt'
  git add .gitattributes ':(literal):x.txt'
  git commit -q --no-verify -m init
  git switch -q -c topic
  printf 'theirs\n' > ':x.txt'
  git commit -q --no-verify -am topic
  git switch -q main
  printf 'ours\n' > ':x.txt'
  git commit -q --no-verify -am main
  run git merge topic
  [ "${status}" -ne 0 ]
  git add ':(literal):x.txt'
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *":x.txt:1"* ]]
}

@test "a diff.orderFile that cannot be read does not block commits" {
  git config diff.orderFile "${BATS_TEST_TMPDIR}/missing-order"
  printf '<<<<<<<<<< not a marker\n' > a.txt
  git add a.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "a revert at a rebase stop compares with what the revert brings back" {
  printf 'base\n' > x.txt
  printf '<<<<<<< fixture\n' > fixture.txt
  git add x.txt fixture.txt
  git commit -q --no-verify -m init
  git rm -q fixture.txt
  printf 'one\n' > x.txt
  git commit -q --no-verify -am "drop the fixture"
  local dropped
  dropped="$(git rev-parse HEAD)"
  printf 'two\n' > x.txt
  git commit -q --no-verify -am "edit again"
  git commit -q --no-verify --allow-empty -m "last"
  GIT_SEQUENCE_EDITOR="sed -i '1s/^pick/edit/'" git rebase -q -i HEAD~1
  run git revert --no-edit "${dropped}"
  [ "${status}" -ne 0 ]
  printf 'resolved\n' > x.txt
  git add x.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
}

@test "a REBASE_HEAD left behind with no rebase running changes nothing" {
  git commit -q --no-verify --allow-empty -m init
  git switch -q -c side
  printf '<<<<<<< HEAD\n' > m.txt
  git add m.txt
  git commit -q --no-verify -m side
  git rev-parse HEAD > .git/REBASE_HEAD
  git switch -q main
  printf '<<<<<<< HEAD\n' > m.txt
  git add m.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"m.txt:1"* ]]
  # Its commit gone: still no blocking, and still checked.
  printf '%040d\n' 0 | tr 0 d > .git/REBASE_HEAD
  printf 'm.txt conflict-markers=allowed\n' > .gitattributes
  git add .gitattributes
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  printf '>>>>>>> topic\n' > c.txt
  git add c.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"c.txt:1"* ]]
}

@test "an operation head naming a missing commit neither blocks nor skips the check" {
  git commit -q --no-verify --allow-empty -m init
  printf '%040d\n' 0 | tr 0 d > .git/MERGE_HEAD
  printf 'm.txt conflict-markers=allowed\n' > .gitattributes
  printf '<<<<<<< HEAD\n' > m.txt
  git add .gitattributes m.txt
  run bash "${HOOK}"
  [ "${status}" -eq 0 ]
  printf '>>>>>>> topic\n' > c.txt
  git add c.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"c.txt:1"* ]]
}

@test "exported shell or library settings change nothing" {
  printf 'notes.txt conflict-markers=ALLOWED\n' > .gitattributes
  printf '<<<<<<< HEAD\n' > notes.txt
  git add .gitattributes notes.txt
  local setting
  for setting in BASHOPTS=nocasematch DYBATPHO_MODULES=bogus; do
    run env "${setting}" bash "${HOOK}"
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"notes.txt:1"* ]]
  done
}

@test "a rename source never carries over to the next file listed" {
  printf 'fixtures/** conflict-markers=allowed\n' > .gitattributes
  mkdir fixtures fixtures2
  printf 'line %s\n' 1 2 3 4 5 6 7 8 > fixtures/a.txt
  printf '<<<<<<< fixture\n' >> fixtures/a.txt
  git add .gitattributes fixtures/a.txt
  git commit -q --no-verify -m init
  git mv fixtures/a.txt fixtures/b.txt
  printf '>>>>>>> end\n' >> fixtures/b.txt
  head -n 5 fixtures/b.txt > fixtures2/c.txt
  printf '<<<<<<< fixture\n' >> fixtures2/c.txt
  git add fixtures/b.txt fixtures2/c.txt
  run bash "${HOOK}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"fixtures2/c.txt:6"* ]]
}
