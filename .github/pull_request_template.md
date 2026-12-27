## Outcome

Describe the user-visible result and why this boundary is the right one.

## Contract impact

- [ ] No public API/ABI/protocol change
- [ ] Documentation and source-free consumer fixtures updated
- [ ] Provider-visible bytes unchanged
- [ ] Cache invalidation is intentional and tested
- [ ] TinyKG contract unchanged or explicitly revised

## Evidence

- [ ] 已执行 AGENTS.md 提交前清单(粘贴 `zig build gate:pr` 尾部 Build Summary)
- [ ] 无密钥 / 无二进制

## Bench targets

<!-- 可选:只有由评测失败引出的改动才填;其余删掉本节或写"不涉及"。
     五行都保持 `- key: value` 的写法,键名不改,重跑时按它取题目。多个 suite 就写多行 targets。 -->

- targets: `<suite>`: `<task>`, `<task>`
- failure: `<AutoFA code | unknown>` — 一句话说明失败原因
- baseline: job `<id>`; analysis `<id | none>`
- switch: `default` | `--preview=<name>`
- rerun: job `<id>`; `<task>` `<passes>/<attempts>`, … | `not yet rerun`
