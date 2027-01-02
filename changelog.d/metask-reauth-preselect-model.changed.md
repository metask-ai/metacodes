- **Preselect the current model when re-signing in to Metask.**
  After `/login --reauth` (or choosing to sign in again from `/login`), the
  confirmation model picker now preselects the session's current model (and
  compatible reasoning effort) when offered by the new account, explains when
  the previous model is unavailable on the new account, states before
  confirming that the choice applies to this session and future default, and
  switches only after confirmation.
