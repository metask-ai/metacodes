- **One-time notice when `METASK_API_BASE_URL` is set without a target base URL.**
  Setting `METASK_API_BASE_URL` alone does not redirect requests or credentials
  (it only recognizes a Metask address for request formatting). Startup now
  emits a one-time notice pointing to `--base-url` / `METACODES_BASE_URL`
  without printing credentials or the URL, and documentation clarifies the
  distinction between destination selection and dialect recognition.
