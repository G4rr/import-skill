# import-skill-tool

Install AI agent skills (SKILL.md) into Claude Code, GitHub Copilot, or OpenAI Codex from a local path or git URL.

## Scripts

| Script | Platform |
|---|---|
| `import_skill.sh` | Linux / macOS / WSL |
| `import_skill.ps1` | Windows (PowerShell 5.1+) |

## Usage

```bash
# Bash
import_skill.sh -a <agent> [-e personal|project] [-n name] [-f] [-t] <source>

# PowerShell
.\import_skill.ps1 -a <agent> [-e personal|project] [-n name] [-f] [-t] <source>
```

### Options

| Flag | Description |
|---|---|
| `-a` | Target agent: `claude`, `copilot`, or `codex` (**required**) |
| `-e` | Scope: `personal` (default) or `project` |
| `-n` | Override skill name (single-skill imports only) |
| `-f` | Force-overwrite an existing skill with different content |
| `-t` | Smoke-test: run a headless prompt against the agent CLI (costs tokens) |

### Source formats

- **Directory with `SKILL.md`** — single skill install
- **Directory without `SKILL.md`** — bulk import (scans all `SKILL.md` files recursively)
- **`.md` file** — wrapped into `<name>/SKILL.md` automatically
- **Git URL** (`https://…` or `git@…`) — shallow-cloned to a temp dir, then imported

## Destination mapping

| Agent | Personal | Project |
|---|---|---|
| `claude` | `~/.claude/skills/<name>` | `.claude/skills/<name>` |
| `copilot` | `~/.copilot/skills/<name>` | `.github/skills/<name>` |
| `codex` | `~/.codex/skills/<name>` | `.agents/skills/<name>` |

Project scope anchors to the git repo root, or the current directory if not in a repo.

## Examples

```bash
# Install a local skill for Claude (personal)
./import_skill.sh -a claude ~/my-skills/vuln-triage

# Bulk-import a skills repo for Codex (project scope)
./import_skill.sh -a codex -e project ./skills/

# Import from GitHub and smoke-test
./import_skill.sh -a copilot -t https://github.com/org/skills-repo.git

# PowerShell — force overwrite
.\import_skill.ps1 -a claude -f C:\skills\my-skill
```

## Validation

Each skill is validated before and after install:

- `SKILL.md` must exist and start with a `---` YAML frontmatter block
- `name` field: required, `lowercase-with-hyphens` format
- `description` field: required, non-empty
- Content hash is verified post-copy to detect partial writes
- Identical skills (same hash) are silently skipped; differing skills require `-f`

See [docs/SKILL_FORMAT.md](docs/SKILL_FORMAT.md) for the full skill authoring guide.

## After install

| Agent | How to pick up new skills |
|---|---|
| Claude Code | Start a new session or run `/skills` |
| Copilot CLI | Run `/skills reload`, then `/skills info <name>` |
| Codex | Restart the session; use the `/skills` selector |
