# SKILL.md Format Reference

A skill is a directory containing a `SKILL.md` file. The directory name should match the skill's `name` field.

```
my-skill/
├── SKILL.md          # required
└── references/       # optional supporting files
    └── guide.md
```

## Frontmatter

`SKILL.md` must open with a YAML frontmatter block:

```markdown
---
name: my-skill
description: One-line description shown in the agent's skill list.
---

# My Skill

Full instructions go here...
```

### Required fields

| Field | Rules |
|---|---|
| `name` | Lowercase letters, digits, and hyphens only. Must match `^[a-z0-9]+(-[a-z0-9]+)*$`. Should match the directory name. |
| `description` | Non-empty string. Keep it short — this is the agent's index entry. |

### Optional fields

Additional frontmatter fields are passed through unchanged and may be used by the target agent.

## Content guidelines

- Keep `SKILL.md` under **500 lines**. Move detailed reference material to a `references/` subdirectory.
- Write instructions in the imperative ("Run X", "Check Y") so the agent can follow them directly.
- Avoid embedding large data blobs; link to reference files instead.

## Bulk layout

To ship multiple skills in one repository, put each skill in its own subdirectory:

```
skills-repo/
├── skill-one/
│   └── SKILL.md
├── skill-two/
│   ├── SKILL.md
│   └── references/
│       └── extra.md
└── skill-three/
    └── SKILL.md
```

Pass the parent directory to `import_skill` and all skills are installed in one run.

## Minimal example

```markdown
---
name: hello-world
description: Greet the user with a friendly message.
---

When the user says hello, respond with a warm greeting and offer to help.
```

## Windows / WSL notes

- The importer strips UTF-8 BOM and CRLF line endings when reading frontmatter, so files edited on Windows work correctly on both platforms.
- Avoid spaces in skill directory names — use hyphens instead.
