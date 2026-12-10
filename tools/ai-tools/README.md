# zedit

A prototype companion command for `zaif`: exact text replacement
without dumping whole files through the model. It is **not** part of the zaif
build and is not shipped in any release archive - install it separately if you
want it, and the agent only sees it when it is on PATH.

## Install

```sh
./install.sh              # -> ~/.local/bin/zedit
PREFIX=/usr/local ./install.sh
```

Then name it in the AI config so the model knows it exists (the part after
`=` is shown to the model as a one-line usage hint):

```json
{"extra_tools": ["zedit=exact text replace: zedit replace --file F --old-file A --new-file B"]}
```

A bare name is usually ignored: without a hint the model has no reason to guess
the CLI and falls back to bash.

## Commands

```sh
zedit replace --file F --old 'x' --new 'y'      # one occurrence
zedit replace --file F --old-file A --new-file B  # multiline snippets
zedit replace --file F --old 'x' --new 'y' --all  # every occurrence
zedit replace --file F --old 'x' --new 'y' --expect 2
zedit read --file F --start 10 --end 25
```

Every call prints one JSON object and exits 0 or 1:

```json
{"ok": true, "file": "p.py", "replacements": 1, "bytes_before": 812, "bytes_after": 815}
{"ok": false, "error": "ambiguous", "found": 3, "hint": "add surrounding context, or pass --all"}
```

Refusals are deliberate: empty snippets, unexpected occurrence counts and
ambiguous matches fail instead of guessing, so a wrong edit cannot silently
rewrite a file.

## Measured effect

`tools/ai-smoke/ab.py --repeats 5` on deepseek-chat, 5 tasks (25 runs per arm):

| arm | pass | turns | tokens | cost |
| --- | --- | --- | --- | --- |
| bash only | 25/25 | 4.12 +/- 0.78 | 8,273 +/- 8,710 | $0.0303 |
| with zedit | 25/25 | 4.32 +/- 0.63 | 6,763 +/- 3,393 | $0.0222 |

The whole difference sits in the edit-heavy task (a 480 line file, one
condition to change): 20,020 +/- 15,274 tokens with bash versus
11,938 +/- 4,966 with zedit, and the command was used in 5/5 runs. On tasks
without edits the arms are within noise.

### Priming is not free

An explicit nudge ("when a file is long, use the exact-replace command") on the
same three tasks, 3 repeats each, both models, arms isolated:

| model | list only | with nudge |
| --- | --- | --- |
| deepseek-flash | 5.7 turns / 15.4k tokens | **5.3 / 10.8k** |
| deepseek-v4-pro | **5.9 / 12.2k** | 6.1 / 15.7k |

Pass rate is 9/9 in every arm, so the nudge moves work, not correctness: it pays
on the cheap model and costs on the strong one, which is what `tool_profile: auto`
encodes. (An earlier table here was wrong: the harness reused session directories
across arms, so the second arm resumed the first arm's conversation. ab.py now
keeps every arm in its own path and session name.)
## Why a separate command

The agent already has bash, so an installed command needs no new tool schema,
no provider changes and no bytes in the zaif binary. A final version could be a
small Zig binary (zcli would cover the argument parsing) instead of Python; the
contract that matters is the JSON output and the exit code.
