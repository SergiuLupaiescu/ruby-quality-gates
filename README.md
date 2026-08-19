# ruby-quality-gates

Makes Claude self-correcting on Ruby.

Every time the agent edits a Ruby file, RuboCop and Reek run on **that file alone** and the
findings go straight back into context — with each code smell mapped to the refactoring
that resolves it. The agent fixes its own mess before you ever read the diff.

> **Status: Phase 0 (proof of loop).** The hook works end to end and is verified against
> real analyzers. Not yet published to a marketplace. See [Known limits](#known-limits).

## What the agent actually sees

```
ruby-quality-gates — order_processor.rb

78 auto-correctable offences — do not hand-edit these, run:
  rubocop -A --force-exclusion "app/order_processor.rb"

RuboCop — needs a decision
  L177  Metrics/AbcSize: Assignment Branch Condition size for `parse` is too high. [20.42/17]

Reek — design smells
  L3  ControlParameter (OrderProcessor#process): is controlled by argument 'flag'
        → split into two methods instead of branching on a caller's flag
  L4  DuplicateMethodCall (OrderProcessor#process): calls 'order.subtotal' 3 times
        → assign the repeated call to a local variable
  L2  FeatureEnvy (OrderProcessor#process): refers to 'order' more than self
        → move this behavior onto the class it keeps referring to

Fix what you introduced. Pre-existing issues are not your concern unless the user asked.
```

Three design decisions carry most of the value:

1. **Auto-correctable offenses are counted, not listed.** 78 `Style/StringLiterals`
   warnings are noise; `rubocop -A` fixes them for free. Only offenses needing judgment
   get enumerated, which keeps the injected context small.
2. **Every smell carries its refactoring.** `FeatureEnvy: refers to 'order' more than self`
   is not an instruction. "Move this behavior onto the class it keeps referring to" is.
   Without the mapping, models thrash.
3. **Unparseable files collapse to one line.** If RuboCop can't parse the file, every
   other cop result is fiction — see [Known limits](#known-limits).

## Install

```
/plugin marketplace add /path/to/ruby-quality-gates
/plugin install ruby-quality-gates
```

Requires `rubocop` and `reek` on PATH. Missing binaries are not an error — the gate stays
silent rather than nagging.

## Configuration

| Variable | Effect |
| --- | --- |
| `RUBY_GATES_DISABLE=1` | Turn the gate off entirely |
| `RUBY_GATES_SKIP_REEK=1` | RuboCop only — saves ~1.4s per edit |

## Known limits

**Set `TargetRubyVersion`.** RuboCop defaults to the **Ruby 2.7** parser when no
`.rubocop.yml` is present, and reports all modern syntax — endless methods, hash
shorthand — as syntax errors. This produced 10 fabricated offenses on the gate's own
source during development. The gate now detects this and emits a single diagnostic
instead, but the real fix is in your project:

```yaml
AllCops:
  TargetRubyVersion: 3.2
```

**Latency, measured (Windows 11, Ruby 3.2.2):**

| step | time |
| --- | --- |
| Ruby boot | 0.18s |
| RuboCop (no server) | 2.75s |
| Reek | 1.39s |
| **total per edit** | **~5.1s** |

RuboCop's `--server` mode cuts its share to ~0.4s, but it **requires `fork` and so does
not work on Windows** — the binary prints `server is not supported by this Ruby` and lints
nothing. The gate detects this via `Process.respond_to?(:fork)` and omits the flag.

So expect roughly **2s per edit on macOS/Linux and 5s on Windows**. Five seconds is too
slow to sit in front of every edit, which is the main thing Phase 0 established: the
heavier analyzers belong on a `Stop` hook with `asyncRewake`, leaving `PostToolUse` for
only the cheapest checks.

**No baseline yet.** On an existing codebase the gate reports pre-existing violations, not
just newly introduced ones. Until baselining lands, the closing "fix what you introduced"
instruction is the only thing keeping the agent from refactoring the world.

## Testing

```
test/run_hook.sh [file]
```

Feeds a synthetic `PostToolUse` payload to the hook exactly as Claude Code would, printing
raw stdout, exit code, and the rendered `additionalContext`.

Verified fail-safe (exit 0, no output, no stderr) for: non-Ruby files, nonexistent files,
non-edit tools, malformed JSON, empty stdin, and the kill switch.

## License

MIT
