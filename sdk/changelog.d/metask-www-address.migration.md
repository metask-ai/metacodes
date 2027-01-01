- A Host that passes `https://napi.metask-ai.com` as `base_url` changes it to
  `https://www.metask-ai.com`: the old address is no longer recognized as Metask.
- A Host that passes no `base_url` for Anthropic Messages checks that its key and
  model names are valid on `https://www.metask-ai.com`. A `web_search` backend at
  `https://napi.metask-ai.com` needs its own `api_key` and `model` there.
