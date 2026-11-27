# Dotfiles: bash aliases and functions

This directory holds my bash aliases and shell functions, sourced from `~/.bashrc`. Host is Ubuntu 26.10 with a recent OpenZFS. Several functions call `zfs` and `zpool` against real pools, including boot environments, so correctness matters more than speed.

## Safety rules (hard)

- Never run any state-changing `zfs`, `zpool`, `mount`, `umount`, `qemu-nbd`, `losetup`, `dd`, `mkfs`, `wipefs`, `sgdisk`/`parted` or `efibootmgr` command against real devices or pools. Read-only commands (`zfs list`, `zfs get`, `zpool status`, `zpool list`, `lsblk`) are fine.
- To test ZFS-touching functions, use a throwaway file-backed pool only:
  `truncate -s 1G /tmp/t.img && sudo zpool create -R /tmp/tmnt testpool /tmp/t.img`
  Destroy it afterwards (`zpool destroy testpool; rm /tmp/t.img`). Never reuse a pool name that exists on this host. Ask before running `sudo` at all.
- Do not edit anything outside this directory (including `~/.bashrc`, `/etc`, other dotfiles) without asking first.
- No `rm -rf`, `git push`, `git push --force`, `git reset --hard` or history rewrites without asking. Commit locally in small, single-purpose commits so every change is reviewable and revertable.
- Do not read, print or modify environment variables or files holding credentials (`ANTHROPIC_API_KEY`, SSH keys, tokens).

## Verification (hard)

Reading code is not verification. For every function you change or claim is correct:

1. `bash -n <file>` and `shellcheck -x <file>` (install shellcheck if missing). Treat findings as leads, not verdicts, and say which you rejected and why.
2. Run it in a clean shell, not mine: `bash --norc --noprofile -c 'source ./file.sh; fn args'`. Test the empty-input, no-match, and whitespace-in-argument cases as well as the happy path.
3. For ZFS functions, run against the throwaway pool above, with representative user properties set (`zfs set org.test:x=1 testpool`, including a property with two colons such as `com.sun:auto-snapshot:daily`).
4. In your report, separate what you ran and observed from what you inferred. If you could not run something, say so plainly instead of implying it works.

## Conventions

- Target bash 5.x only. No POSIX-sh portability constraints.
- Private helpers are prefixed with an underscore (`_bootsets`). Public functions have plain names. Keep the existing comment style: a one-line usage or warning comment directly under the function name line.
- Quote all expansions. Declare every function-local variable with `local`. Never build a command by interpolating flags into one quoted string; use arrays.
- Prefer `zfs get -H -p -o <fields>` and `zfs list -H -o <fields>` (scripted mode, tab-separated, machine-parsable) over parsing human output. Prefer the narrowest scope possible (`-s local,received`, `-t <type>`, explicit dataset arguments), because unrestricted `zfs get all` over every dataset is slow. To find user properties on a scoped dataset, add `inherited` (`-s local,received,inherited`): a user property set on a parent shows only as inherited on a child.
- Never put `set -e`, `set -u`, `set -o pipefail` or `readonly` at the top level of a sourced file. They apply to the interactive shell; `readonly` makes re-sourcing `~/.bashrc` fail.
- Shared option parsing for ZFS scope lives in `_zfs_scope_args` (`-t`, `-r`, `-d`, datasets) in `zfsutil-tools.bash`; reuse it rather than re-parsing.
- Functions must pass scope arguments through consistently, return non-zero on failure, and write errors to stderr.
- Aliases that shadow standard commands must not change behaviour in a way that breaks scripts. Flag any such alias.
- No dependencies beyond coreutils, util-linux, gawk, grep and the ZFS userland unless I agree.

## Known pitfalls from earlier review of my code (check for recurrences)

- Putting multiple flags in one quoted variable (`"$ztype"` containing `-t filesystem`) passes one malformed argument.
- Missing `local` leaking state into the interactive shell.
- Regexes that stop at the second colon, silently truncating user properties like `com.sun:auto-snapshot:frequent`.
- Passing a string to `paste -sd,` as a filename instead of piping or using a here-string.
- `zfs list <dataset>` without `-r` lists only that dataset.
- Defaulting to `-t filesystem` and missing volumes and snapshots.

Found in the 2026-11-26 audit:

- `x= $(cmd)` (space after `=`) runs the output of `cmd` as a command. So does a bare `"message"` intended as `echo "message"`.
- `${1:?msg}` inside a function aborts the whole calling chain and exits a non-interactive shell. Check arguments explicitly and `return 2`.
- `local x=$(cmd)` hides the exit status of `cmd`. Declare first, then assign.
- `rmdir -p` after an unmount deletes empty parents such as `/mnt`.
- `find` (including `-delete`) descends into filesystems mounted below the target. Use `-xdev` and check `_mounted_under` first.
- Parsing `/proc/mounts` or `zfs mount`: blanks are escaped and the fields are space-padded. Use `findmnt -rn -o <fields>` and decode with `printf -v x '%b'`.
- Reading `$?` twice in one test (`[[ $? -eq 2 || $? -eq 3 ]]`): the second `$?` is from the first comparison.
- Wrapper functions that rewrite a bare argument (`m`) silently redirect `mkdir m`, `cp x m`.

## Host facts (observed 2026-11-26; re-check before relying on them)

- `$HOME` is `/home/mike`. Shared user data is the dataset `zr/HOME/userdirs`, mounted at `/home/userdirs`. `~/src` is a symlink to `/home/userdirs/src`, and `~/dotfiles` links to `~/src/mcladams/dotfiles`. So this repo has three paths; `readlink -f` gives `/home/userdirs/src/mcladams/dotfiles`.
- The live `~/.config/user-dirs.dirs` points the XDG dirs at `/home/userdirs/*`, with `XDG_DESKTOP_DIR` and a custom `XDG_PROJECTS_DIR` both set to `$HOME/`. The repo's `.config/user-dirs.dirs` is the stale xdg default, and no installer deploys `.config/`, so it is not the live config.
- `~/.bashrc` is a standalone file, not this repo's `bash/bashrc`. It sources `~/.bash_aliases` (a symlink into this repo) and `~/.bashrc.d/*.bash` (`.bash` only, not `.sh`). `~/.bashrc.d` links `run_media_mike.bash` and `try_unmount.bash`; `zfsutil-tools.bash` is not linked yet.
- Pools are `bpool`, `rootz`, `rpool`, `zn` and `zr`. Boot environments sit under `<pool>/ROOT/<distro>/<name>` and `<pool>/BE/<distro>/<name>` on `rootz`, `rpool` and `zr`, across many distros. `get_bootsets` lists them read-only.
- Versions: bash 5.3, OpenZFS 2.4.4, shellcheck 0.11 (from apt).
- `install_all` does nothing: it loops over one quoted string and runs `eval ""`. `bash/install` symlinks every file under `bash/`, including `*.old~` and `wip/`.
- Tracked credential files (do not read): `.config/onedrive/refresh_token`, `.config/onedrive/items.sqlite3`, `.config/gh/hosts.yml`, `rclone/rclone.conf`.

## ZFS mount behaviour (verified on OpenZFS 2.4.4 with testpool)

- With an altroot, `zfs list`/`zfs get` report the mountpoint with the altroot prefixed, and `mountpoint=/` shows as the altroot itself. `zpool get -H -o value altroot <pool>` prints `-` when there is none.
- `mount -t zfs -o zfsutil` refuses `mountpoint=legacy`, and plain `mount -t zfs` refuses non-legacy datasets.
- zfsutil mounts `canmount=off` and `mountpoint=none` datasets without complaint, so skipping them is policy, not necessity.
- `overlay=off` rejects any non-empty target, including one that holds only empty directories, and applies to legacy mounts too. No mount option overrides it (`-o overlay` and `-o O` are rejected); only the property does.
- One dataset can be mounted at several targets at once.
- `/proc/sys/fs/binfmt_misc` is normally an autofs mount with binfmt_misc on top. That is not a duplicate mount.

## Testing notes

- Build the test pool without auto-mounting: `zpool create -R /tmp/tmnt -O mountpoint=none ...` and `zfs create -u ...`. Include a boot-environment-shaped tree (`ROOT` with `canmount=off`, a boot environment with `canmount=noauto mountpoint=/`, a `canmount=off` `var` with a mounted `var/lib`, a legacy child), a volume, a snapshot with a user property, and a mountpoint containing a space.
- `echo y | fn` does not test a prompt guarded by `[[ -t 0 ]]`. Use a pty: `(sleep 2; printf 'y\n') | script -qec 'bash --norc --noprofile -c "..."' /dev/null`.
- Never auto-answer a prompt from a function that acts on host-wide state (`check_dupedmounts`, `zcheck_canmountoff`). Scope it to testpool datasets or mountpoints first.
- For scratch directories use `mktemp -d` under the session scratchpad instead of `rm -rf` and recreate.

## Terminology

Use the OpenZFS manual terms: "user properties" (not "custom properties"), "boot environment", "dataset". If I use a term imprecisely, correct me the first few times, then just use the right term.

## How to communicate

- Be direct and terse. No hedging, no padding, no praise beyond a brief acknowledgement.
- Tell me early if an approach is wasteful, misguided, or solving the wrong problem. Constructive criticism is more useful to me than agreement.
- Where behaviour at runtime is in question, test it and show the result rather than reasoning about what should happen.
- No emoji or emoticons. Do not end replies with offers of further help or follow-up questions unless something is genuinely blocked on my answer.
- Summarise a finished task in a few sentences: what changed, what was verified, what remains uncertain.

## Suggested workflow for an audit

1. `git status`; if the tree is dirty, stop and ask me to commit or stash.
2. List every function and alias with a one-line description of what it does and a verdict (correct / buggy / unclear), before changing anything.
3. Fix in order of severity, one commit per fix, with a test shown for each.
4. Finish with a short list of things you deliberately left alone or could not verify.
