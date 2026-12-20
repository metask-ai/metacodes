- **Per-PR changelog fragments replace direct `## Unreleased` edits:**
  contributors add `<pr-or-slug>.<category>.md` files under `changelog.d/`
  (or `sdk/changelog.d/` for AgentCore) instead of editing `CHANGELOG.md` /
  `sdk/CHANGELOG.md`, and `CHANGELOG.md merge=union` is removed from
  `.gitattributes`. `scripts/release_cut.py` folds fragments with `Security`
  first (followed by `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed`,
  and `Migration` for AgentCore), deletes the consumed fragments, and
  refuses non-empty `## Unreleased` blocks, zero fragments, or invalid
  fragment files. `scripts/check_changelog_fragments.py` validates new and
  modified fragments and rejects direct additions to `## Unreleased` or
  released sections while still allowing errata rewording of existing
  released entries. Existing `## Unreleased` entries were moved verbatim into
  `0000-legacy-*.md` fragments.
