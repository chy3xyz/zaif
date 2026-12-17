# zaif scenario tests

`run.py` tells short stories that chain the 1.0 features, where
`tools/ai-smoke/run.py` checks one behaviour at a time. A scenario starts a
real `zaif` against the scripted fake provider (`tools/ai-smoke/fake_server.py`),
does a small sequence of things a person would do, and checks the state the
story leaves behind: the transcript, the prompt the model saw, the life log,
the backups, the socket.

| scenario | story |
| --- | --- |
| `first-day` | a brand-new session runs a task, the life log records it, `zaif log` shows it, and the next run continues the same transcript |
| `facets-memory` | two facet voices share one `<ai root>/memory` store; switching the facet changes the `## Persona` prompt but keeps what was remembered |
| `migrate-old` | a pre-version session: `--check` sees it, `--dry-run` says what would change, `zaif migrate` upgrades it with a backup and it still runs |
| `attach` | a running REPL opens `attach.sock`; a second terminal attaches, sees the live reply, its line lands in the same transcript, detaching leaves the REPL alive |
| `capabilities` | `zaif capabilities --json` reports the session's workdir, limits and `sandbox: none` authority |
| `prompt-surface` | a `skills_dir` file is listed in the prompt and a zcli note appears only when `zcli` is on PATH |

## Run

```sh
make scenarios                      # all of them
python3 tools/scenarios/run.py attach   # one scenario
python3 tools/scenarios/run.py --keep   # keep the scratch directory
```

`make scenarios` builds the binary first (like `make smoke`). The suite is
part of `make ci` and of the GitHub CI workflow. Scratch state goes to a
temporary directory and is removed on success.
