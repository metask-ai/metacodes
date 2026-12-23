- **A session with several large screenshots keeps working in the terminal
  interface:** the images a request carries are now held to what is left of
  its 16 MiB after the system prompt, the tool definitions and the
  conversation text, with room to spare, instead of to 16 MiB of images on
  their own. Before, reading one screenshot of about 3 MB per turn failed
  from the fourth turn on with `CheckpointBudgetExhausted`, and every later
  turn failed the same way. When the images no longer fit, the oldest ones
  the model has already seen are replaced with a placeholder, so a session
  that was stuck this way continues with its next message.
  `metacodes -p` holds a request's images the same way, so a long run there
  may replace an old image one turn sooner than before.
