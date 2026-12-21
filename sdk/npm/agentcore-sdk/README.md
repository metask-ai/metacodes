# @metask-labs/agentcore-sdk

The AgentCore C ABI SDK bundle for C, Zig and Rust hosts: the header, the
static and shared libraries, the Zig and Rust bindings, the runtime assets and
`manifest.json`. Node.js and Electron hosts use `@metask-labs/agentcore`
instead.

```sh
npm install @metask-labs/agentcore-sdk
```

npm installs the bundle for the machine it runs on from
`@metask-labs/agentcore-sdk-<platform>-<arch>`. `resolve()` says where it is:

```js
const { resolve } = require('@metask-labs/agentcore-sdk');

const bundle = resolve();
bundle.root;          // the bundle directory, with manifest.json directly inside
bundle.includeDir;    // include/metask/agentcore.h
bundle.libDir;        // the static and shared libraries
bundle.sharedLibrary; // the library a host loads at run time
bundle.target;        // for example "x86_64-linux-gnu"
bundle.manifest;      // the parsed manifest.json
```

A C host compiles against `includeDir` and links the static library in
`libDir` with the system libraries `manifest.link.system_libraries` and
`manifest.link.system_frameworks` name; on glibc, a gcc link also needs `-lm`,
which `system_libraries` does not list. A Zig host depends on
`<root>/bindings/zig`, and a Rust host on the crate in `<root>/bindings/rust`,
built for `manifest.target.zig_target` or `manifest.target.rust_target`.
[doc/AGENTCORE_BINARY_ABI.md](https://github.com/metask-ai/metacodes/blob/main/doc/AGENTCORE_BINARY_ABI.md)
describes the bundle and how each language consumes it.

## Another platform

npm installs the bundle for the machine it runs on. To fetch another
platform's bundle, say so at install time, and name it when you resolve:

```sh
npm install --os=win32 --cpu=x64
```

```js
resolve({ platform: 'win32', arch: 'x64' });
```

## Versions

The main package and every platform package carry the same version, and
`resolve()` refuses a platform package of another version.
