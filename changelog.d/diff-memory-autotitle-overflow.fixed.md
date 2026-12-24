- Edit, Write, ApplyPatch and NotebookEdit no longer use gigabytes of memory to show
  the diff of a small change to a large file. The diff compares only the lines
  between the unchanged start and end; when that part is still too large, the
  shown diff replaces it as a whole. The file write and the tool result are
  unchanged.
- A model name with ten or more digits in a row, such as
  `claude-opus-4-20261224001`, no longer crashes session auto-titling or a
  Bedrock request. Auto-titling treats the name as an unknown Claude version;
  a Bedrock request reads such a digit run as no version number.
