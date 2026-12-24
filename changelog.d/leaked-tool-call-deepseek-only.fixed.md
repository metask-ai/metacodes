- Tool calls written in the message text are restored only for DeepSeek models:
  the model name contains `deepseek`, or the endpoint is DeepSeek's. Text from
  any other model is left as it is.
- Text that shows the call syntax on lines indented as code, in a list item, in
  a block quote or inside a longer code fence, or that only ends a sentence with
  a closing `calls` or `invoke` tag, is left as it is.
- An incomplete written call and a reply cut off at the output limit no longer
  reset each other's count. Both counts start again only after a reply that is
  neither, and a reply whose call was recovered from text leaves them where
  they were.
