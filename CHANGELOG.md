# Changelog

## Unreleased

- Rename the `observatory.raku` example to `session-workflow.raku`; its server
  is now named `work`.
- Add the `explain-query.raku` example, which shows how a query filter is
  planned, and `resize-panes.raku`, which splits, resizes and kills panes.
- Document the `Server` class with a directory of its methods by task.
- Document the `SessionRef`, `WindowRef` and `PaneRef` classes with a
  directory of their methods by task.
- Link the issue tracker from the package metadata.
- Show installing the examples from the zef release and running a saved
  program in the examples guide. `session-workflow.raku` and
  `batch-recovery.raku` print `Stopped the tmux server and removed its socket`
  and no longer test `/proc`; the example check now fails an example that
  leaves a tmux process behind.
- Add `Server.start-program` and `Server.run-program`, which run a program from
  a list of literal arguments in a session the call creates. `start-program`
  hands back a `Program`, which waits for the exit status or signal, reads
  bounded output, sends a signal and removes only what the start created. A
  pane that something else respawns or empties is refused and left alone.
  Global `pane-created`, `pane-died` and `after-capture-pane` hooks do not run
  for the program. `run-program` does all of that in one call and hands back a
  `Completion`: the exit and the output. The program run needs tmux 3.7 or
  newer; an older daemon is refused with `X::LibTmux::Unsupported` before
  anything is created. The end of a program's output can be missing when the
  program ends right after writing it; the exit status and signal are exact.
  The session is named `libtmux-program-`, the PID of the caller and eight
  hexadecimal digits. A program that cannot be executed ends with status 127 or
  126.
- Fix calls that start at once on a new `Server`. They could fail while the
  registry still loaded, or send tmux a command line that had lost arguments,
  including the one that names the server.
- Fix calls that failed on a busy machine with tmux 3.7 or newer. tmux stops a
  format after 100 ms, and the library then could not identify the daemon or
  took it for another one. It now asks again.
- Add the `run-program.raku` example, with a README section and a native
  guide section that quote it.
- Add `capabilities.json`, generated from the capability registry, with the
  `program-argv` and `program-owned` entries, both from tmux 3.7.

## 0.0.1 - 2026-11-13

- Initial release.
