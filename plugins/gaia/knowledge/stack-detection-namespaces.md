# Stack Detection Namespaces

## Two-Namespace Design

The stack pipeline uses two distinct naming namespaces for the same concept —
the technology ecosystem — and they serve different purposes:

| Namespace | Examples | Used by |
|---|---|---|
| **Ecosystem name** | `python`, `go`, `embedded`, `node`, `angular` | `detect-signals.sh` — written to `stacks[].name`, or to `stacks[].language` in its proposal draft |
| **Canonical persona token** | `python-dev`, `go-dev`, `embedded-dev`, `ts-dev`, `angular-dev` | `load-stack-persona.sh` — resolved to an agent `.md` file |

The ecosystem name is the raw signal produced by file-marker detection. The
canonical persona token is the `-dev`-suffixed identifier that the persona
pipeline, story frontmatter, and agent routing all use.

## Mapping

`load-stack-persona.sh` maps a persona token to an agent filename. It also maps
the language declared in `stacks[].language` of `project-config.yaml` (for
example `typescript`, `node` or `bash`) to a persona token. It never reads
`stacks[].name`.

`detect-signals.sh` writes ecosystem names in two different places:

- Detection and `--merge-into` write them to `stacks[].name`, with no
  `language`.
- Only the proposal draft (`--stacks-path-mode proposal`) writes them to
  `stacks[].language`.

A config whose stacks were filled in by `--merge-into` therefore declares no
language and has no configured persona: the file markers decide, and one note on
stderr says that the language is missing. Add `language:` to the stack entry
(for example with `/gaia-config-stack`) to choose the persona from the config.

Selected mappings:

| Ecosystem name | Canonical persona token | Agent file |
|---|---|---|
| `node` / `angular` | `ts-dev` / `angular-dev` | `typescript-dev.md` / `angular-dev.md` |
| `python` | `python-dev` | `python-dev.md` |
| `go` | `go-dev` | `go-dev.md` |
| `embedded` | `embedded-dev` | `embedded-dev.md` |
| (explicit-only) | `bash-dev` | `bash-dev.md` |

## Why bash-dev Is Explicit-Only

`bash-dev` has no file-marker in the ecosystem namespace. Shell scripts
(`*.sh`) appear in almost every polyglot repository, so detecting bash by
file-glob would misclassify the vast majority of projects. The bash stack is
resolved only through:

- An explicit `--stack bash-dev` flag passed to `load-stack-persona.sh`
- A `stack: bash-dev` field in a story's YAML frontmatter
- `language: bash` on the declared stack in `project-config.yaml`
  (`stacks[].language`)

`detect-signals.sh` includes a note in its source code documenting this
explicit-only behaviour so that contributors adding a new bash auto-detect
heuristic understand the intentional design decision.

## Where Each Script Lives

- `scripts/detect-signals.sh` — ecosystem-name detection; emits JSON
- `scripts/load-stack-persona.sh` — persona-token resolution and agent file loading
