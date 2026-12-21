# @metask-labs/agentcore

Install the Node.js API and native SDK together for macOS or glibc Linux
(x64 and arm64) or Windows x64 (MSVC).

```sh
npm install @metask-labs/agentcore
```

Node.js 18+ and Electron main processes use the
[Node API](https://github.com/metask-ai/metacodes/blob/main/sdk/node/README.md).
The addon loads the same shared library as native hosts.

```js
const { Runtime } = require('@metask-labs/agentcore');
const runtime = new Runtime({ tools: [] });
runtime.close();
```

## C, Zig and Rust

Call `resolve()` at build time to locate the installed SDK. It reads the
manifest without loading the addon or the shared library.

```sh
node -p "require('@metask-labs/agentcore').resolve().root"
```

- C and C++ use `includeDir` and `libDir`, or load `sharedLibrary`.
  Link the system libraries and frameworks in `manifest.link`. A static
  link with GCC on glibc Linux also needs `-lm`.
- Zig uses `<root>/bindings/zig` with `manifest.target.zig_target`.
- Rust uses the crate at `<root>/bindings/rust` with `manifest.target.rust_target`.

The [binary SDK guide](https://github.com/metask-ai/metacodes/blob/main/doc/AGENTCORE_BINARY_ABI.md)
describes link inputs and runtime assets. Keep the SDK layout intact when
deploying the runtime tools your application uses.

## Packaging a Node application

Keep the JS entry points, package metadata, licenses, `addonPath`,
`manifestPath`, `sharedLibrary` and required runtime assets in their original
locations. Node applications can omit the static library, headers and Zig
and Rust bindings from the application they ship.

## Another target

npm installs the matching platform package as an optional dependency.
Keep optional dependencies enabled. To prepare a Windows x64 build on
another host, install the target package and request it explicitly.

```sh
npm install --os=win32 --cpu=x64 @metask-labs/agentcore
node -p "require('@metask-labs/agentcore').resolve({ platform: 'win32', arch: 'x64' }).root"
```
