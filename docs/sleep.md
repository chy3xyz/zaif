# Sleep: consolidating memory between days

> **Status: design note — not implemented.** There is no `zaif sleep`
> command, no sleep configuration and no wake-up brief in the code today.
> This page records an idea and the places where it would attach.

## The idea

A day of zaif work leaves traces: one `life.log` line per finished task, a
`transcript.json`, `log/result.md`, the memory index and its notes. Keeping
those up to date happens inline today: the model edits `memory/index.md`
when it remembers to, while the user is waiting.

Sleep-time compute (e.g. [arXiv:2504.13171]) makes the complementary
argument: spend the compute when nobody is waiting. Put the agent to sleep
after the day — replay what happened, consolidate what is worth keeping,
and leave a short note for the next morning.

One line: **a day spends context to do the work; sleep spends idle time to
keep the memory.**

```text
day     -> traces in life.log, transcript, result.md
sleep   -> replay -> consolidate -> dream -> wake
morning -> a short wake-up brief, better recall, less re-explaining
```

### Compaction is not sleep

`compaction` in a session is a daytime nap: it shrinks the current context
so the current task can keep going. Sleep is across sessions and across
days: it changes what the agent remembers at all. They have different
inputs, different outputs and different budgets.

| | compaction | sleep |
| --- | --- | --- |
| when | inside one run, at a token threshold | between days, when idle |
| input | the current transcript | life.log + transcripts + result.md + memory |
| output | a shorter transcript | memory/index.md, notes, wake-up brief |
| scope | one session | every session (facet sessions share a memory store) |

## What zaif already has

| piece | role in a sleep pass |
| --- | --- |
| `life.log` (`zaif log`) | the day's index: time, session, workdir, outcome, task first line, turn/token/cost delta, model — a cursor over it is the cheap "is there anything new?" test |
| `transcript.json` | what happened, in more detail than a life.log line |
| `log/result.md` | what a run did and which files it changed |
| `memory/index.md` + `*.md` notes | the long-term memory the sleep pass rewrites; `memory_max_chars` (default 4000) clips the index |
| `persona.md`, facets | who the agent is — owned by the user; sleep should not edit them |
| `zaif recall` | the read path: keyword, all terms on one line, ranked by occurrences and recency |
| `zaif commands` | the command registry — commands that paid off |
| session config | `sandbox`, `sandbox_network`, budgets, `max_turns` … for the sleep run itself |
| `zaif web --serve` | the long-running process that could notice an idle gateway (today there is no daemon) |

What is missing is the pass itself: something that reads the day even when
the user does not think to type "write this down", and that keeps the index
within the 4000-character budget by merging and deleting, not only appending.

See [guide.md#persona-and-memory](guide.md#persona-and-memory) for the
current meaning of these files.

## The cycle

### 1. Replay

Start from a cursor: the last `life.log` line (or byte offset) a sleep pass
has consumed. With no new lines there is nothing to do — print
`nothing to consolidate` and exit 0 without a model call.

For the new lines, read the transcript tail and `log/result.md` of the
sessions that were active. Look for what is worth next time: a decision, a
path, a failed approach, a preference the user stated.

### 2. Consolidate

Rewrite `memory/index.md` inside its budget: add new lines, merge two lines
that say the same thing, drop what is stale, point at a `memory/*.md` note
for the detail.

Every new line carries where it came from: session, date, `life.log` line
(and note or result.md path). A claim with no pointer is not written.

### 3. Dream

The associative step: join the day with older entries — "this flaky test
looks like the one from three sessions ago" — and write those thoughts to
`dreams/`, with a confidence and a pointer. Dreams are hypotheses. They do
not enter `memory/index.md` or the prompt until a later pass (or the user)
confirms them, so the model's speculation never becomes a "fact" it quotes
back to itself.

### 4. Wake

Write a `memory/wake.md` brief, bounded at about ten lines: what happened
yesterday, the one or two lessons, a thing to follow up. Adding it as one
small prompt block the next morning is a separate decision — the first
version could leave the file for the model to read.

## Design rules

- **Plain files, reviewable.** A night's work is a diff: index lines added,
  merged, removed; new notes; the report. It can be `git diff`ed, edited or
  reverted.
- **Persona stays the user's.** Sleep never edits `persona.md` or a facet;
  at most it writes a `persona.proposed.diff` for approval.
- **Evidence or it did not happen.** Every new memory line points at the
  trace it came from.
- **Read-only, offline.** A sleep run uses `sandbox: "read-only"` and
  `sandbox_network: false`; it does not run work commands. Its own writes
  are limited to its memory directory and sleep state.
- **A separate `sleep` session.** Its transcript is throwaway; it must not
  become part of a working session's transcript.
- **Code before model.** Deduping, counting, sorting, clipping to
  `memory_max_chars` and the cursor are arithmetic. The model is for the
  semantic part: is this worth keeping, are these two the same thing.
- **Budgeted.** A cheap sleep model, a small `max_turns`, a nightly token
  or dollar cap, and the cost showing in `zaif --stats` like everything else.
- **One writer.** Facet sessions share `<AI root>/memory`: only one sleep
  pass may write at a time, under a lock, and merges must not lose a line.
- **Nothing swiped by stealth.** New lines in memory are what the next run's
  prompt sees; that is the same trust boundary as the instruction guard.

## A possible interface

Names here are proposals, not shipped behaviour:

```text
zaif sleep [--since 24h] [--dry-run] [--auto]
           [--session NAME] [--model M] [--max-cost USD]
```

- `--dry-run` prints the diff and the would-be notes without writing.
- `sleep/state.json` holds the cursor and last run time; a run with no new
  traces skips without a request.
- `sleep/YYYY-MM-DD.md` is the night's report: what was added, merged or
  removed, what it cost.
- `--auto` is the hook for a scheduler (launchd/systemd, or the
  `zaif web --serve` gateway if it grows an idle check).

Before any of that exists, the same loop can be tried by hand: a
sleep-prompt in a skill and a scheduled `zaif -p ... --session sleep` run.

## Phasing

| step | what it is | needs code? |
| --- | --- | --- |
| 0 | sleep prompt + skill, run by the OS scheduler once a day | no |
| 1 | `zaif sleep` with cursor, report and `--dry-run` | yes |
| 2 | automatic trigger: scheduler, or gateway idle check; new traces only, once a night | yes |
| 3 | wake brief in the next prompt; a self-test on old memories | yes |
| 4 | optional: precompute likely next questions during sleep (the sleep-time compute paper's original sense) | yes |

## How we would know it works

- fewer times the user has to re-explain something the agent was told
  before;
- recall hit rate on probes whose answer is only in an old transcript;
- average prompt/context size, and how much of `memory/index.md` is fresh;
- the nightly cost in tokens and dollars;
- a two-week on/off comparison, with the probes captured before the switch.

Suggest one automatic probe after each sleep: draw a few facts from old
transcripts and ask the agent questions that need them. A sleep pass that
does not improve answers is just tokens spent.

## Open questions

- Trigger: there is no daemon today; is an OS timer good enough, or should
  `zaif web --serve` own the idle check?
- Is the sleep workflow a built-in prompt or a skill the user can read and
  edit?
- Does `wake.md` belong in the prompt every run, or only in a session's
  first run of the day?
- Defaults for model, budget and schedule: what is "a night" — one day, or
  "since the last successful sleep"?
- Are dreams worth anything, or will they just add noise? They are cheap to
  keep out of the index while we find out.
- Is `memory_max_chars = 4000` the right fixed budget, or should sleep
  manage a tiered index?

---

Related: [guide.md#persona-and-memory](guide.md#persona-and-memory),
[vision.md](vision.md), [session-format.md](session-format.md).
