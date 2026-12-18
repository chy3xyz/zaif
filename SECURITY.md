# Security policy

## Supported versions

The latest release (0.8.x) is supported. Fixes land on `main` and in the next
tagged release.

## Reporting a vulnerability

Please report security issues **privately** — not in a public issue:

https://github.com/chy3xyz/zaif/security/advisories/new

(Security → Report a vulnerability on the repository's Security tab.)
Include the version, platform, a reproduction step and the impact you see.
This is a small project maintained in spare time: we will acknowledge the
report as soon as possible and coordinate a fix and a disclosure date with you.

## The threat model, in one place

zaif is a personal agent. The bash tool runs commands with **your user's
authority**. By default there is no confirmation prompt and no sandbox. The
full, current accounting is in [docs/capabilities.md](docs/capabilities.md) —
every limit with the line that enforces it. The short version:

- **Prompt injection is in scope.** Anything the agent reads — repository
  files, a fetched page, an issue, command output, a skill, an MCP tool
  description — is untrusted text. A model can be talked into running a
  command. A sandbox, a separate account, or a container is the boundary; the
  instruction guard only reports after the fact.
- **The optional sandbox** (`sandbox: "workspace"` or `"read-only"`, plus
  `sandbox_network`) wraps the bash child tree: macOS `sandbox-exec` (Seatbelt),
  Linux `bwrap`. `workspace` allows writes only to the workdir, `/tmp` and
  `<session>/log/outputs`. It does not cover reads, process execution,
  signals, or actions by another process. A missing helper fails the call
  instead of running unsandboxed.
- **Hooks** (`hooks.pre_bash` / `post_bash`) are your own code and run with
  your authority. They are not a boundary.
- **MCP servers** are child processes with bash's authority and the filtered
  bash environment plus their configured `env`. Their tool descriptions are
  untrusted prompt text.
- **Secrets**: the bash environment is filtered for `*_KEY`, `*_TOKEN`,
  `*_SECRET`, `*_PASSWORD`, … (allow with `bash_env_allow`); the provider API
  key is held by the zaif process. Session files and the web token are 0600
  in 0700 directories. The web token is carried in the URL — use `--read-only`
  for a screen you only watch, and terminate TLS in front of the gateway.
- **The web gateway** binds locally by default; a read-only token applies to
  the whole session's web channel, so every browser on a read-only session is
  read-only. The attach socket is owner-only (0600) and the session lock stays
  with the REPL.

Out of scope: anything that assumes the attacker already has your OS user
account (they have your authority), and the models' own behaviour. If you are
not sure whether something is a boundary or just a documented limit, read
`docs/capabilities.md`; it is the contract.

## Hardening checklist

```json
{ "sandbox": "workspace", "sandbox_network": false }
```

- run untrusted work in a container or a separate account, or with `sandbox`
  set;
- prefer `--read-only` web tokens for viewing; keep the gateway behind TLS;
- keep the AI directory and sessions owner-only; use `zaif export` to move
  sessions, not a shared folder.
