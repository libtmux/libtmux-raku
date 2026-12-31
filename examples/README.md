<!-- libtmux-logo -->
<div align="center">
  <picture>
    <source srcset="../assets/logo.svg" type="image/svg+xml">
    <img src="../assets/logo.png" width="128" height="128" alt="libtmux for Raku">
  </picture>
</div>
<!-- /libtmux-logo -->

<div align="center">

# libtmux Raku examples

</div>

Complete programs that start a private tmux server, do one job and close it.
Install the library, with tmux 3.3a or newer on `PATH`:

```console
$ zef install 'LibTmux:ver<0.0.1+>:auth<zef:libtmux>'
```

Save a program under its name and run it with `raku`.

| Task | Program | Raku facilities |
| --- | --- | --- |
| Create and find panes | [Quickstart](quickstart.raku) | Objects, `LEAVE`, a native predicate |
| Resize and remove panes | [Resize panes](resize-panes.raku) | `resize`, `kill`, fresh snapshots |
| Select wide panes | [Pane queries](query-panes.raku) | Typed selections, query hashes, `grep`, `map`, `sort` |
| Choose where a query runs | [Query plan](explain-query.raku) | `explain-panes`, `:pushdown` |
| Add a status pane | [Floating panes](floating-panes.raku) | Capability checks and a tiled fallback |
| Watch pane output | [Watch output](watch-output.raku) | `Promise`, `Supply`, `react`, `whenever` |
| Run a program to its end | [Run a program](run-program.raku) | Literal arguments, `Completion`, a capability check |
| Combine the workflow | [Session workflow](session-workflow.raku) | Events, captured graphs and query plans |
| Recover after a command fails | [Batch recovery](batch-recovery.raku) | Typed outcomes and explicit recovery |

## Create and find panes

[`quickstart.raku`](quickstart.raku) splits one pane, titles both and finds
`editor` in a fresh snapshot. The earlier snapshot still has one pane.

```console
$ raku quickstart.raku
```

It prints `editor: 2 panes`.

## Resize and remove panes

[`resize-panes.raku`](resize-panes.raku) splits a pane, resizes the window and
the first pane, then kills the second pane. A fresh snapshot reads each result.

```console
$ raku resize-panes.raku
```

It prints `window: 100x20`, `editor: 30 columns` and `panes: 1`.

## Select wide panes

[`query-panes.raku`](query-panes.raku) creates `editor`, `tests` and `logs`.
`.where` selects wide panes, `.filter` finds `editor`, `.single` checks the
count, and `.grep`, `.map` and `.sort` list the rest.

```console
$ raku query-panes.raku
```

It prints `Wide pane: editor` and `Other panes: logs, tests`.

- Bind a typed selection with `:=`; `=` copies it into a plain array.
- Repeated traversal reads the captured members and does not refresh tmux.

## Choose where a query runs

[`explain-query.raku`](explain-query.raku) explains two pane queries, runs one,
and shows `:pushdown<require>` refusing the query that keeps a title test local.

```console
$ raku explain-query.raku
```

It prints whether each query is fully pushed to tmux, the filter tmux gets,
the match, and the refusal.

## Add a status pane

[`floating-panes.raku`](floating-panes.raku) creates an empty `status` pane:
floating when the daemon reports `pane-floating`, tiled otherwise.

```console
$ raku floating-panes.raku
```

It prints `Status pane: floating` or `Status pane: tiled`, then `status`.

## Watch pane output

[`watch-output.raku`](watch-output.raku) subscribes to pane-output events, sends
text to `cat` and collects the echoed bytes with `react` and `whenever`. Then it
checks the captured screen.

```console
$ raku watch-output.raku
```

It prints `hello from Raku` and `Screen capture confirmed`.

- A deadline bounds the wait.
- Several subscribers can share one connection.
- Sending text and pressing Enter are separate calls.

## Run a program to its end

[`run-program.raku`](run-program.raku) runs `/bin/sh` with two literal
arguments in a session of its own, waits for it and reads its output and exit
status. It needs tmux 3.7 or newer and asks the capability first.

```console
$ raku run-program.raku
```

It prints `two words` and `$HOME; *`, then `truncated: False` and
`exit status: 3`. On an older tmux it prints
`This tmux is older than the program run needs`.

## Run the complete session workflow

[`session-workflow.raku`](session-workflow.raku) creates panes, sends input,
watches control-mode output and captures the screen. It filters a snapshot,
then compares an exact source query with the captured pane.

```console
$ raku session-workflow.raku
```

The output includes `Session: 2 panes`, `editor: hello from Raku` and
`Stopped the tmux server and removed its socket`.

## Recover after a command fails

[`batch-recovery.raku`](batch-recovery.raku) sets an option, sends an invalid
command and checks that the next command was skipped. It then removes the
first effect.

```console
$ raku batch-recovery.raku
```

It prints the `Complete`, `Failed` and `Skipped` outcomes, then
`Recovery: removed the first effect explicitly` and
`Stopped the tmux server and removed its socket`.

A failed batch does not undo commands that already succeeded.

## Select a tmux executable

Every program except the quickstart takes `--tmux=PATH`. The quickstart runs
`tmux` from `PATH`.
