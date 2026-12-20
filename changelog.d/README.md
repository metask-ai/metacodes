# Changelog fragments

Add one Markdown file per change instead of editing `CHANGELOG.md` directly.

File name: `<pr-or-slug>.<category>.md`, lowercase ASCII, matching:

```text
^[a-z0-9][a-z0-9._-]*\.(security|added|changed|deprecated|removed|fixed)\.md$
```

Prefer `<pr-number>.<category>.md` when the PR number is known, or a short
unique slug such as `<branch-slug>.<category>.md` otherwise.

Body: UTF-8 with LF line endings, one or more list items starting with `- `
(continuation lines indented by at least two spaces), and no `#` heading lines.
Symlinks and subdirectories are rejected.

`scripts/release_cut.py` folds fragments into `CHANGELOG.md` in order
`Security`, `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed` (sorted by
filename within each category) and deletes the consumed fragments.
