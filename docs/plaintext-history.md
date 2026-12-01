# Removing plaintext browser data from profile history

`backup_firefox` and `backup_thunderbird` store a profile's private databases
encrypted (`create_encrypted_*.age`) and delete the plaintext source they
replace. The plaintext copies committed before that still sit in the history
of each profile repository. This page covers the script that finds them, and
the full checklist to roll the new backups out and clean that history.

## `scripts/plaintext_history.sh`

Reads a **mirror clone** of one profile repository and prints what to run. It
never rewrites history, never pushes, and clones nothing itself.

```bash
git clone --mirror git@github.com:tuandzung/FirefoxPersonal.git /tmp/fp.git
~/Dotfiles/scripts/plaintext_history.sh /tmp/fp.git
```

| Option | Meaning |
|---|---|
| `MIRROR` | Bare mirror clone of the profile repository (required) |
| `-o`, `--output FILE` | Where to write the path list; default `<mirror>-plaintext-paths.txt` |
| `-l`, `--log-level LEVEL` | `trace`, `debug`, `info` (default), `warn`, `error` |
| `-h`, `--help` | Show help |

### What it does

1. **Refuses to go on while a branch still holds plaintext at its tip.** One
   repository holds several profiles, one per branch, and `filter-repo`
   rewrites them all. A tip with plaintext means that profile is not backed
   up yet, and removing those paths would drop its only stored copy. The
   script names the branch and exits 1.
2. Lists every path ever committed, on any branch, that is plaintext browser
   data:
   - `create_places.sqlite`, `create_favicons.sqlite`,
     `create_storage.sqlite`, `create_cookies.sqlite`;
   - everything under `storage/default/moz-extension+++*/`.

   It leaves out `encrypted_` sources and the `.keep` placeholders of empty
   folders.
3. Writes that list to the output file and prints, to stdout:
   - the `git filter-repo --invert-paths --paths-from-file …` command;
   - a loop that lists the `.sqlite` files at each branch tip, to check the
     result;
   - the force-push.

Exit status: 0 when the list is written or there is nothing to remove, 1 when
the mirror is not a bare clone or a branch is not backed up yet.

### Limits

- It matches on path names only. A plaintext file under another name, or a
  path committed by hand outside the backups, is not found.
- `git filter-repo` is not installed by this repository: get it from your
  package manager or `pipx install git-filter-repo`.
- Rewriting does not remove the old commits from GitHub at once; they stay
  reachable by SHA until GitHub collects them. Ask GitHub Support to purge
  them if that matters.

## Checklist

### 1. Land the branch

- [ ] Review `refactor/browser-profiles` (`hunk diff main refactor/browser-profiles`).
- [ ] `git rebase main` on the branch, then `git merge --ff-only refactor/browser-profiles` on `main`.
- [ ] Push `main` when ready.

### 2. Apply the new setup

The work profiles are now named `enterprise_<company>` (`enterprise_TCV`), and
a machine lays them down only when it selects that company for browser or mail
profiles.

- [ ] In every other Dotfiles checkout, after pulling:
      `git submodule sync && git submodule update --init` so the profile
      submodules check out at their new paths, then remove the leftover
      `profiles/work` folders once `git status` shows nothing in them.
- [ ] Close zen and betterbird, then move the live profiles to their new names:
      `mv ~/.config/zen/profiles/work ~/.config/zen/profiles/enterprise_TCV` and
      `mv ~/.config/thunderbird/profiles/work ~/.config/thunderbird/profiles/enterprise_TCV`
      (and `~/.config/firefox/profiles/work` on a firefox machine). Skip this
      and chezmoi lays down a fresh `enterprise_TCV`, leaving the live `work`
      profile orphaned.
- [ ] `chezmoi init` — regenerates the config without the old `diff` hook and
      asks the two new questions; answer `TCV` to both on a machine that
      should hold the TCV profiles. Until then `chezmoi diff` fails: the old
      hook sources the deleted `scripts/logger.sh`.
- [ ] Delete `~/.config/update_browser_profiles.sh`; chezmoi does not remove it.
- [ ] `chezmoi diff --exclude encrypted,templates` and `chezmoi status`, then `chezmoi apply`.
- [ ] `command -v backup_firefox backup_thunderbird chezmoi-dycrypt` finds all three.

### 3. First backup, per application

Do this for zen with `backup_firefox`, then for betterbird with
`backup_thunderbird`. Expect about a second per encrypted file, a few minutes
per profile, on every run.

- [ ] Close the application (the script refuses to run while it is open).
- [ ] `backup_firefox --dry-run --profile personal` and read what it would do.
- [ ] `backup_firefox` for real (all profiles), or one `--profile` at a time.
- [ ] `chezmoi status` reports no "inconsistent state".
- [ ] In each profile submodule (`home/dot_config/zen/profiles/{personal,enterprise_TCV}`,
      `home/dot_config/thunderbird/profiles/{personal,enterprise_TCV}`):
  - [ ] `git status`: plaintext `create_*.sqlite` and extension storage
        files deleted, `create_encrypted_*.age` files added.
  - [ ] Commit and push inside the submodule.
- [ ] Commit the submodule pointer bumps in Dotfiles, on their own.

### 4. Decide about the firefox profiles

`FirefoxPersonal.git` also holds the firefox profiles: personal on the default
branch, `enterprise_TCV` on the branch still called `work`. This machine uses zen, so they are never backed up
here, and step 5 stops on them.

- [ ] Either back them up with `backup_firefox` on a machine whose
      `.browser` is `FIREFOX`, and push;
- [ ] or, if those profiles are obsolete, delete their branches on GitHub
      first (their data is then gone from the repository for good).

### 5. Rewrite history, per repository

Once for `FirefoxPersonal.git` (branches `zen-personal`, `zen-work`, and the
firefox ones), once for `Thunderbird.git` (default branch and `work`). The
branches kept their names when the profiles became `enterprise_TCV`.

- [ ] Every profile of the repository is backed up and pushed (steps 3–4).
- [ ] `git-filter-repo` is installed.
- [ ] `git clone --mirror <url> /tmp/<name>.git`
- [ ] `scripts/plaintext_history.sh /tmp/<name>.git` exits 0.
- [ ] Read the path list file; nothing in it is needed in plain form.
- [ ] Run the printed `git filter-repo` command in the mirror.
- [ ] Run the printed check: each branch tip lists `create_encrypted_*.age`
      and no plaintext `.sqlite`.
- [ ] `git remote add origin <url>` and `git push --force --mirror origin`.
- [ ] Optional: ask GitHub Support to purge the old commits.

### 6. Follow the rewrite everywhere

- [ ] On every machine with a checkout, in each profile submodule: check
      `git status` is clean, then
      `git fetch origin && git reset --hard origin/<branch>`.
- [ ] Commit the new submodule pointers in Dotfiles. Older Dotfiles commits
      keep pointing at SHAs that no longer exist; checking one out will not
      fetch its submodule.

### 7. Leftovers, when convenient

- [ ] The fish completion of `chezmoi-dycrypt`
      (`home/dot_config/fish/functions/__caran_dycrypt_complete.fish`) still
      offers `enterprise-<x>` identities; the keys are named `enterprise_<x>`.
- [ ] On a firefox machine, check that `backup_firefox` refuses to run while
      firefox is open: its process pattern `lib/firefox/firefox` has not been
      checked against a real firefox.
