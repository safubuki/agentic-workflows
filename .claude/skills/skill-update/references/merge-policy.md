# Skill Update Merge Policy

## Target and Workspace Discovery

- The target is the `turtle-skills-neo` library root (a folder with `skills/` and `sets/common.txt`). It is found by walking up from the script, or via an ancestor that contains `turtle-skills-neo` (also `git_home/turtle-skills-neo`). `-TargetRoot` overrides this.
- The workspace defaults to the parent of the library root (for example `C:\git_home`). `-WorkspaceRoot` overrides this.

## Source Discovery

- Scan the workspace for directories whose path ends with `.agents/skills`, `.claude/skills`, `.github/skills`, `.grok/skills`, or the legacy `.agent/skills`.
- Only look at `<project>/.X/skills` and one grouping level below it (`<group>/<project>/.X/skills`). Deeper folders are tutorial samples or copies.
- Exclude the whole `turtle-skills-neo` repo to avoid importing the library back into itself.
- Skip generated and third-party directories: `.git`, `node_modules`, `dist`, `build`, `.next`, `coverage`, `__pycache__`, virtual environments (`.venv*`, `venv*`, `site-packages` — Python packages such as fastapi and typer ship their own `.agents/skills`), work and temp copies (`.work`, `.tmp`, `tmp`, `.codex-runtime`), backups (`.skills-backups`, `.skill-variants`), and `samples`.
- Skip skills listed in `sets/retired.txt` of the library. Retired skills still exist in older projects; without this list every update would bring them back.

## Canonical Target

- Write into `skills/` of the library. The library keeps exactly one copy of each skill; there are no `.agents` / `.claude` / `.github` mirrors inside the library.
- Projects get agent-specific folders from `setup_script/install-skills.mjs`. Its stamp file `.turtle-skills-install.json` is a file, not a skill folder, so it is never collected.
- Do not delete target-only skills. This keeps locally created library skills, such as `skill-update`, intact.

## Skill-Level Freshness Gate

Before any file-level merge, each skill that already exists in the target is compared as a whole:

- Target date: if `git status` shows uncommitted changes in the target skill folder, treat it as "now"; otherwise use the newest commit that touched the folder in the library repo.
- Source date: the newest Git commit date among the project copies of the skill (file timestamp when the file is not tracked). **Copies whose content equals the library file are skipped**: a copy written by install-skills is uncommitted and has a fresh timestamp, but it is not a newer version.
- If the target date is the same or newer, keep the target untouched and report the skill in `KeptNewerTarget`. This protects skills that were edited, merged, or slimmed down in the library (removed files are not re-added and newer text is not replaced by older copies).
- Otherwise fall through to the file-level merge below.

## Same-Name Skill Handling

Same-name skills are merged file by file.

1. Build candidates by skill name and relative file path.
2. Hash each candidate file. The hash ignores CRLF/LF differences, so a Git checkout with CRLF and an LF copy count as the same file.
3. If all hashes are identical, keep one representative.
4. If hashes differ, choose a canonical variant and store non-selected variants.

## Canonical Variant Ranking

For most Markdown and YAML files:

1. Newer Git commit date wins.
2. If tied or unavailable, newer filesystem timestamp wins.
3. If tied, larger file wins.
4. If tied, the variant with more identical copies wins.

Scripts follow the same order. (They used to prefer the larger file, which let an older script whose help text named `.github/skills` replace a newer library version naming `.agents/skills`.)

For accumulated project references:

1. Larger file wins, because overview records only grow.
2. If tied, newer Git commit date wins.
3. If tied, newer filesystem timestamp wins.
4. If tied, the variant with more identical copies wins.

Accumulated project references include `*-overview` skills and files named `references/implementation-patterns.md`, `references/project-details.md`, or `references/current-issues-qa.md`.

## Conflict Preservation

When a non-canonical variant exists, store one representative copy under:

```text
.skill-variants/{skill-name}/{hash-prefix}/{relative-path}
```

The manifest records:

- selected hash and source
- selected Git date when available
- non-selected hashes
- non-selected representative path
- all sources that shared that variant

## Update Behavior

- Copy only when the target file is missing or the hash differs.
- Keep existing target files when they are already identical.
- Write `.skills-aggregation-manifest.json` only on apply.
- Re-run dry-run after apply to check for remaining changes.
