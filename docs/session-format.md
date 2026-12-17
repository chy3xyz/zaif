# Session format

This is the on-disk contract for a zaif session. The current format is
**version 1**. `transcript.json` and `state/meta.json` both carry a top-level
`"version": 1`; a reader accepts older files and refuses a format it does
not know rather than rewriting it. Tooling can rely on the shapes below.

## Directory layout

The AI root is `$ZAIF_AI_DIR`, or `<cache>/zaif/ai` where `<cache>` is
`$ZAIF_CACHE_DIR` or `~/.cache/zaif`. A session is one subdirectory there;
its name is the session name: 1-64 characters of `A-Za-z0-9._-`, not starting
with `.`. Anything else in the root is not a session.

```text
<AI root>/
  config.json                    shared config inherited by new sessions
  life.log                       the life log, one JSON line per task
  facets/<name>.md               named persona facets
  memory/                        memory store shared by facet sessions
  <session>/
    config.json                  session config (all keys optional)
    persona.md                   optional persona document
    memory/index.md              long-term memory index (+ note *.md files)
    transcript.json              the transcript, format 1 (below)
    log/result.md                last run's result and changed-file summary
    log/outputs/<N>.out          saved command output files
    state/meta.json              counters and transcript hash, format 1 (below)
    state/transcript.last_good.json   last good transcript copy (same shape)
    state/trim-<N>.json          pre-trim transcript copies (same shape)
    state/session.lock           flock lock file
    state/pre-migrate-*.bak      backups written by zaif migrate
    attach.sock                  optional REPL attach socket
```

`config.json` is an ordinary settings object (its keys and defaults are in
[guide.md](guide.md)); it is not versioned and unknown keys are ignored.
Persona, memory, result, log and output files are free text and not part of
the JSON contract. `attach.sock` is runtime state and `state/session.lock`
is internal. The transcript snapshots (`transcript.last_good.json` and
`trim-<N>.json`) keep the transcript shape and may still be at an older
version, which readers accept.

`zaif export` carries the durable files of this layout and leaves the runtime
state behind (`attach.sock`, `state/session.lock`, the transcript snapshots
and migration backups, `*.tmp`); `zaif import` restores them (see
[guide.md](guide.md#export-and-import)).

Files are owner-only: modes `0600` for files and `0700` for directories.

## transcript.json

```json
{"version": 1, "items": [ ... ]}
```

`version` is the integer format version. `items` is an ordered array, oldest
first. Each item is an object whose `role` is one of:

### user

`content` is either a string

```json
{"role": "user", "content": "fix the failing test"}
```

or an array of content parts. The parts a run writes are `input_text` and
`input_image`:

```json
{"role": "user", "content": [
  {"type": "input_text", "text": "describe this image"},
  {"type": "input_image",
   "image_url": "data:image/png;base64,iVBOR...",
   "detail": "auto"}
]}
```

`image_url` is a data URL. Readers also recognise parts whose type is
`image_url` or `image` as images (for example when an image has to be
stripped after a provider rejects it).

### assistant

`content` is a string (it may be empty). `tool_calls` is optional and, when
present, an array of calls:

```json
{"role": "assistant",
 "content": "",
 "tool_calls": [{
   "id": "call_1",
   "type": "function",
   "function": {"name": "bash", "arguments": "{\"command\":\"ls\",\"description\":\"list files\"}"}
 }]}
```

`arguments` is a JSON-encoded string, not an object. `bash` is the only tool.

### tool

One item per tool call, with the `tool_call_id` of the assistant call it
answers:

```json
{"role": "tool", "tool_call_id": "call_1", "content": "README.md\n"}
```

`content` is a string: the command output or an `[error] ...` result. Results
may carry trailing `[harness] ...` notes (interrupted command, repeated
output, truncated output) that are ordinary text in the same string.

Fields not listed here are ignored when reading; a reader must not reject a
document for an extra field. Items not shaped like the roles above are kept
as they are: the transcript is the model's working memory and the model may
edit or compact it. When `transcript.json` on disk differs from
`meta.transcript_sha`, a run adopts the on-disk items (plus the unsaved tail
it holds) and notes the edit in the transcript.

## state/meta.json

```json
{"version": 1, "turn": 3, "input_tokens": 12345, ...}
```

All fields except `version` are optional: a missing field takes the default
shown. Counters are clamped at zero when read; an out-of-range integer is
ignored rather than fatal. Unknown fields are ignored.

| field | type | default | meaning |
| --- | --- | --- | --- |
| `version` | integer | - | format version; 0.1-era files wrote the string `"0.1"` |
| `turn` | integer | 0 | assistant turns completed |
| `tool_calls`, `bash_calls` | integer | 0 | counters for the session |
| `input_tokens`, `cached_tokens`, `output_tokens` | integer | 0 | cumulative meter totals |
| `cost_usd` | number | 0 | cumulative known spend in USD |
| `cost_known` | boolean | true | false when a used model had no price |
| `t0` | integer | 0 | Unix milliseconds when the session started |
| `last_context_tokens` | integer | 0 | input tokens of the last request |
| `transcript_edits` | integer | 0 | how many transcript edits were adopted |
| `transcript_edit_pending` | boolean | false | an adopted edit is not yet in the last-good copy |
| `transcript_sha` | string | `""` | lowercase hex SHA-256 of the exact bytes of `transcript.json` |
| `saved_len` | integer | 0 | number of transcript items at the last save |
| `model` | string | `""` | the model that last ran |

`transcript_sha` is what separates a model edit from the last write the
agent made. `zaif migrate` recomputes it when it rewrites `transcript.json`,
so the migrated transcript is not mistaken for an edit. A missing or empty
`transcript_sha` means no hash is known; the next run hashes the transcript
it resumed from.

## Versions and compatibility

- Writers always write the current integer version: `1` in both files. The
  shared constant is `session.format_version` in `src/session.zig`.
- Readers accept older files: a transcript with no `version` field (all
  0.1-era transcripts), a meta file with `"version": "0.1"` or no version,
  and any integer below the current one. The string `"1"` is accepted as an
  older spelling; `zaif migrate` turns it into the integer.
- A `version` **newer** than the reader supports is refused: loading returns
  `UnsupportedSessionFormat`, `zaif` says the session is from a newer zaif
  and leaves it alone, and `zaif migrate` also refuses it. Never downgrade
  a newer document by rewriting it with an older shape.
- A `version` of another type or an unknown string is a malformed document.
- Adding an optional field does not bump the version; readers ignore fields
  they do not know. Removing or renaming a field, or changing its type or
  meaning, bumps the integer and ships a migration step. `zaif migrate` is
  the only thing that upgrades files; loading an old session never rewrites
  it, and the next writer simply writes the current shape.

## Migrating a session

```sh
zaif migrate                    # every valid session under the AI root
zaif migrate --session NAME     # just that session
zaif migrate --dry-run          # say what would change, write nothing
zaif migrate --check            # exit 1 if any session needs migrating
```

Migration upgrades the files of a 0.1-era session to format 1:

- adds `"version": 1` to `transcript.json` when it is missing;
- normalises `state/meta.json`'s `"0.1"` (or a missing version) to the
  integer `1`;
- recomputes `meta.transcript_sha` after the transcript rewrite, so the next
  run does not read the added version as a model edit;
- keeps every other field and every transcript item, including fields this
  version does not know. The JSON is written with one-space indentation, so
  its bytes (and therefore its sha) change even though its items do not.

Before a file is replaced its old bytes are copied to
`state/pre-migrate-<ms>-transcript.bak` or
`state/pre-migrate-<ms>-meta.bak` (owner-only). The new file is written to
`<name>.migrate.tmp` and renamed into place. A session whose lock is held by
a running agent is skipped with a message and exit code 1. Running the
command again is a no-op: files already at version 1 are not rewritten and
get no new backup. `--dry-run` and `--check` write nothing (they do not even
create a lock file).

`--check` prints the sessions that need migration and exits 1 when there are
any, 0 when everything is at format 1. It is a read-only check for scripts.
`--dry-run` exits 0 and prints what would be migrated. Sessions with a newer
format or malformed JSON are reported, left untouched, and make the command
exit 1. `--session NAME` with an unknown name exits 1; an invalid session
name exits 2.

## What is not covered

`life.log` entries, `config.json`, `persona.md`, `memory/` and `log/` text
are documented elsewhere in [guide.md](guide.md) and are not part of the
versioned JSON contract. `state/trim-<N>.json` copies are historical
snapshots; they keep whichever transcript version was current when they
were written and are accepted by readers for that version.
