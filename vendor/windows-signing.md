# Windows x64 tool signatures

MetaCodes ships the following four Authenticode-signed tools from the
0.19.2 CloudBase Windows x64 archive (SHA-256
`830bcf7e3e9fcd44d473668a9d3dca48c12f0e8d4a0368472735af921542f607`).
Hangzhou Yuan Renwu Technology Co., Ltd. signed them with a Certum EV
code signing certificate and an RFC 3161 timestamp.

| Signed file and digest record | SHA-256 before signing |
| --- | --- |
| [rg-windows-x86_64.exe](ripgrep/manifest.json) | `a140ac0ec5346e6aa59e13bdb09f001237632bafcede54c13b885e08efcecf64` |
| [busybox-windows-x86_64.exe](busybox/manifest.json) | `36b266923fc5765b42f5f981319f39568498fba60b53ccf26e8fc1e575e2a9a9` |
| [tinykg-windows-x86_64.exe](tinykg/manifest.json) | `61b9281880dda0eaadadf051e16191ee46b8c454771e4639171dd90aed5e8044` |
| [tinykgd-windows-x86_64.exe](tinykg/manifest.json) | `aca73b00590df898c65d0a2741dafd6e7805a78ff3fd4ec6ce7a7495a6481281` |

The unsigned inputs are the files at tag `0.19.2`. For each pair, the signed
file differs only in the PE checksum, the certificate table directory entry
and the appended certificate table. Both TinyKG programs come from upstream
commit `0b04014ba8d0bcb1f9f73c63c12e49f3c2ee1ece`.

## Release and replacement

Reuse the checked-in bytes across releases. Signing a dependency again changes
its digest and can break `doctor --strict` because the CLI embeds the ripgrep
and TinyKG digests at build time. Sign the new `metacodes.exe` separately and
refresh its `files` and `components` entries in the release manifest before
packaging.

When replacing a tool, verify its upstream input as described in the
[ripgrep](ripgrep/README.md), [BusyBox](busybox/README.md) or
[TinyKG](tinykg/README.md) instructions. Record its unsigned hash, sign and
timestamp it, then check the publisher and timestamp on Windows with
`signtool verify /pa /all /tw /v <file>`. Update this record and the signed
`sha256` in its manifest. For TinyKG, update the matching entries in
[`build.zig`](../build.zig) too. Run the corresponding
`scripts/verify_*_binary.py` checks and confirm that the staged CLI passes
`doctor --strict`.
