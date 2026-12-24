- `auth->status` reports `metask.site` and `metask.gateway_override`: the Metask
  site and gateway override the library uses, as addresses without user info,
  query or fragment. On Windows the library now sees `METASK_SITE_URL`,
  `METASK_GATEWAY_URL` and `METACODES_OPENROUTER_URL` values a Host sets while
  it runs.
