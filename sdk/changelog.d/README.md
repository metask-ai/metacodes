# AgentCore changelog fragments

Add one Markdown file per Host-visible change instead of editing
`sdk/CHANGELOG.md` directly.

File name: `<pr-or-slug>.<category>.md`, lowercase ASCII, matching:

```text
^[a-z0-9][a-z0-9._-]*\.(security|added|changed|deprecated|removed|fixed|migration)\.md$
```

Prefer `<pr-number>.<category>.md` when the PR number is known, or a short
unique slug such as `<branch-slug>.<category>.md` otherwise. An AgentCore
release that moves `ABI_REVISION` requires at least one `*.migration.md`
fragment.

Body: UTF-8 with LF line endings, one or more list items starting with `- `
(continuation lines indented by at least two spaces), and no `#` heading lines.
Symlinks and subdirectories are rejected.

`scripts/release_cut.py --agentcore` folds fragments into `sdk/CHANGELOG.md`
in order `Security`, `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed`,
`Migration` (sorted by filename within each category) and deletes the consumed
fragments.
