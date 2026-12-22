- A saved session's `meta.json` (still `format_version` 1) gains optional
  fields: `creator_product` (the product that first wrote the session, kept by
  later writers), `custom_title`, `auto_title`, `created_at_ms` and `archived`.
  Readers that do not know them ignore them, and every writer keeps them, as it
  keeps any other unknown `meta.json` field, across appends, flushes and bundle
  restores.
