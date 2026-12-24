- Tool calls written in the message text are restored only for DeepSeek models
  (the model name contains `deepseek`, or the endpoint is DeepSeek's). With any
  other model such text ends the Run as an ordinary answer. The resend count and
  the continuation count start again only after a reply that is neither
  incomplete nor cut off at the output limit; a reply whose call was recovered
  from text leaves both where they were. No C layout, status code or ABI
  revision change.
