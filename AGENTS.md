# wstk

The WayStep Toolkit: a Zig 0.17.1 library that WayStep
(https://github.com/iainh/waystep) and its programs build from source as
a module rooted at src/wstk.zig. It derives from Window Maker 0.96.0's
WINGs and wrlib. Licence: GPL-2.0-or-later, like Window Maker.

It must not link wlroots. Its programs live beside it (../waystep and
../waystep-*, and Zigonaut's WayStep frontend); a change to its API needs
their builds checked too. They pin a released version, so check them
against this checkout with `zig build --fork=../wstk`.

## File safety (mandatory)

An earlier run deleted the user's whole home directory with `rm -rf "$TMP/home"`
after a heredoc ended early and left `$TMP` empty. To stop that happening again:

- Every shell script starts with `set -eu`, so an unset variable aborts it.
- Never pass a path built from a variable to `rm -rf` unless the variable is
  guarded: `rm -rf "${TMP:?}/home"`. Prefer `trap 'rm -rf "${TMP:?}"' EXIT`
  right after `TMP=$(mktemp -d ...)`.
- Create temporary directories only with `mktemp -d` under the repository's
  `.amp/in/` or under `/tmp`, and delete only what you created.
- Never write to, or delete anything in, the real `$HOME` outside this
  repository. Run programs with a temporary `HOME` in every test.
- Write multi-line scripts to a file with `create_file` and run the file;
  do not pass long heredocs inline to a shell command.
- Commit often. Unpushed work exists only on this one disk.
