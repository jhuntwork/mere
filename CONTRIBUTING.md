# Contributing

Mere requires [Zig](https://ziglang.org/) 0.17.

```sh
zig build          # build
zig build test     # run all tests
zig build test -Dtest-filter="part of a test name"  # run only matching tests
zig fmt --check <files>
```

Design specifications are in `docs/design/`. This file describes the coding
standards. Where code has a valid reason to deviate from one, explain it in an
inline comment at that spot.

## Errors

Errors carry their cause to the person reading the message. Nothing along the
path from the failing call to the CLI may discard it.

- Return failures with `ctx.fail` or `ctx.failFmt` so each one sets a subject
  and details. The record is bound to the error returned; one left behind for a
  different error is not shown. Use `ctx.failWith` when the error name alone
  gives the wrong exit class or no hint, and `ctx.addContext` to say what a
  layer above was doing. Do not return a bare error tag on a path a user can
  reach.
- Keep the cause in the details: the operation that failed, the path or other
  subject, and the underlying error or errno name. Details must say more than
  the error tag already does.
- Do not discard an error with `catch {}`, `catch null`, `catch return;`,
  `catch continue` or `catch break`, or replace it with `catch return error.X`.
  Braces around the one statement make no difference, and neither does writing
  it as the `else |_|` of an `if` or a `while`.
  When dropping one is correct, use `ctx.ignore(result, "why")`, or
  `ctx.valueOrIgnore(result, "why")` to go on with the value if there is one;
  when changing it is, `return ctx.remap(err, error.X)`, which keeps the lower
  record.
  `zig build test` fails on the old patterns, and `zig build error-drops` runs
  only that check. Code with no `Context` to use, because it is what reports
  errors, says why in an `// error-drop: <why>` comment directly above.
- Propagate allocation failure as `OutOfMemory`. Do not turn it into a
  successful result with less data.
- Compose a module's error set from `errors.StandardErrors`, and map to the
  CLI vocabulary once, at the CLI boundary.
- Every error that can reach the CLI has a `getUserFriendlyMessage` entry. A
  user must never see "unknown error".
- A layer that receives an error from below keeps the lower layer's diagnostic
  context when that context already has details.
- A `Context` holds one record at a time. Code that goes on after a failure,
  such as a batch of downloads or a loop over repositories, saves the reason
  with that failure before the next step can replace the record.
- A `Context` is not shared between concurrent tasks. A task returns its
  failure with the cause, as `Transfer` does, and the code that owns the
  `Context` records it.
- A module that can fail for environmental reasons (namespaces, mounts,
  permissions) must be given a way to report, normally the `Context`.

## Allocators

- Take the allocator from the `Context` (`ctx.allocator`). Derive arenas from
  it. Use `ctx.getDiagArena()` for diagnostic strings.
- Do not use `std.heap.page_allocator`, `c_allocator` or a new
  general-purpose allocator in library code. If a direct allocator is
  unavoidable, such as code that runs after `fork`, say why in a comment.
- Memory from a global allocator is invisible to `std.testing.allocator`, so
  leak tests cannot see it.
- Every owned allocation has a matching `defer` or `errdefer`.

## Logging and output

- Library code reports through the `Context` (`ctx.info`, `ctx.err`,
  `ctx.debug`) and `ui.emit` events. It does not write to stdout or stderr, and
  it does not call `std.debug.print`.
- Only the CLI layer writes command output directly.
- `ctx.debug` is for diagnostics shown with `--verbose`. It is not a place to
  put information the user needs to see.

## CLI layer

`src/cli` contains no business logic. A command parses its arguments, calls a
function in the library, and formats the result. Decisions, sorting,
filesystem and process work, and anything another command or a test would want
to call belong below `src/cli`.

## Tests

- A regression test fails before the fix and passes after it. Check that it
  fails.
- Make external effects injectable instead of performing them in tests. Use
  the existing seams: `namespace_runner`, the probe seam and `DummyClient`.
- Test steps run only tests whose names match the step's filter. Name a test
  so that its step runs it, and confirm it ran.
- For allocation-failure coverage, use `std.testing.checkAllAllocationFailures`
  or the `FailingAllocator` loop already used in `kdl.zig` and
  `build_orchestrator.zig`. A failing allocator fails every allocation from the
  chosen index onward, so a swallowed early failure can pass a sweep. Document
  any conversion a sweep cannot guard.
- Before adding a helper or test pattern, search `src/` for how the repository
  already does it.

## Caches

- A cache key covers every input the cached step can read. If a step can read
  a directory, the key covers the directory's contents.
- A verified download replaces a stale cache entry. A stale entry is never
  left in place to conflict with the new one.

## Commit messages and pull requests

The commit message is the permanent public record of a change, and the
pull request description is the same text. Write it for a maintainer
reading the history years from now, who has the diff but was not part of
your session. The diff shows what changed, so the message says why.

### Subject

Write the subject as a command: start with a capital letter, do not end
with a period, and use at most 50 characters. Lead with a verb such as
Add, Cut, Fix, Bump, Make, Start, Stop, Refactor, Reformat, Optimize or
Document, so `Fix the store lock held during admission`, not `Fixed` or
`Fixes`. Do not use a conventional-commit prefix such as `fix:`.

### Body

- Explain why the change is needed and which choices were made.
- Say what a later reader cannot see in the diff: the alternatives that
  were rejected, and what the change makes possible or safe.
- Link the upstream release notes, advisories or issues behind the change
  so a reader can check them.
- Wrap lines at 72 characters, leaving URLs and code as they are.
  Markdown (lists, links, inline code) is welcome and should still read
  well as plain text.
- Keep each commit to one idea.

Leave out how the change was tested or built, results, digests, key
fingerprints, and what you tried. CI covers those for every change, and
in a commit message they only age.
Also leave out claims such as "tests pass", trailers such as
`Co-authored-by`, and notes about who or what wrote the change. First
person is fine for a decision ("we kept the old default because..."),
and not for narrating your testing.

### Example

```text
Fix the store lock held during admission

Admission kept the store lock while it waited on the network, so a slow
mirror blocked every other install. Take the lock only around the write,
and read the network response before it.

This makes admission safe to retry, which a later change relies on.
```
