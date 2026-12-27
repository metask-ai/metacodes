#!/usr/bin/env node
'use strict';
// Build the native addon for this platform, or on Windows for the bundle's
// architecture, and stage it with an AgentCore bundle:
//
//   zig build agentcore:bundle -Dtarget=<target> -Doptimize=ReleaseSafe
//   node sdk/node/scripts/build.js --bundle zig-out/agentcore/<resolved-target>
//
// Output: sdk/node/prebuilds/<platform>-<arch>/{metacodes.node, metacodes-LICENSE,
// the AgentCore shared library, rg, ripgrep-LICENSE-MIT}.
// The addon is compiled with `zig cc` against this Node's own Node-API headers
// (<node prefix>/include/node, or NODE_INCLUDE_DIR) and the repository's
// sdk/metask/agentcore.h. Windows has no import library for the Node-API
// symbols, so there the addon binds them from the host process at load time. Without --bundle only the addon is built. A bundle must
// be the AgentCore release this package declares (scripts/verify_bundle.js), and
// --release refuses a development one, before anything is compiled.

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const here = path.resolve(__dirname, '..');
const repo = path.resolve(here, '..', '..');

function argument(name) {
  const index = process.argv.indexOf(name);
  return index === -1 ? null : process.argv[index + 1];
}

function hostApiHeader(source) {
  const symbols = [...new Set(Array.from(source.matchAll(/\b(napi_\w+)\s*\(/g), (match) => match[1]))].sort();
  return [
    ...symbols.map((name) => `static __typeof__(&${name}) host_${name};`),
    'static BOOL CALLBACK bind_host_api(PINIT_ONCE once, PVOID parameter, PVOID *context) {',
    '  HMODULE host = GetModuleHandleW(L"libnode.dll");',
    '  if (host == NULL) host = GetModuleHandleW(NULL);',
    ...symbols.map((name) => `  if ((host_${name} = (__typeof__(&${name}))GetProcAddress(host, "${name}")) == NULL) return FALSE;`),
    '  return TRUE;',
    '}',
    'static int load_host_api(void) {',
    '  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;',
    '  return InitOnceExecuteOnce(&once, bind_host_api, NULL, NULL);',
    '}',
    ...symbols.map((name) => `#define ${name} host_${name}`),
    '',
  ].join('\n');
}

function addonTarget(manifest) {
  if (!manifest) return { platform: process.platform, arch: process.arch };
  const platform = { linux: 'linux', macos: 'darwin', windows: 'win32' }[manifest.target.os];
  const arch = { aarch64: 'arm64', x86_64: 'x64' }[manifest.target.architecture];
  if (platform !== process.platform || (platform !== 'win32' && arch !== process.arch)) {
    throw new Error(`the bundle is for ${manifest.target.id}, which this ${process.platform}-${process.arch} host cannot build the addon for`);
  }
  return { platform, arch };
}

const bundle = argument('--bundle');
let manifest = null;
let addonFor = addonTarget(null);
if (bundle) {
  const { verifyBundle } = require('./verify_bundle.js');
  try {
    manifest = verifyBundle(bundle, { release: process.argv.includes('--release') });
    addonFor = addonTarget(manifest);
  } catch (error) {
    console.error(`metacodes: cannot package ${bundle}: ${error.message}`);
    process.exit(1);
  }
}
const out = path.resolve(argument('--out') || path.join(here, 'prebuilds', `${addonFor.platform}-${addonFor.arch}`));
const zig = process.env.ZIG || 'zig';
const nodeInclude = process.env.NODE_INCLUDE_DIR || path.join(path.dirname(process.execPath), '..', 'include', 'node');
if (!fs.existsSync(path.join(nodeInclude, 'node_api.h'))) {
  console.error(`metacodes: node_api.h not found in ${nodeInclude}; set NODE_INCLUDE_DIR`);
  process.exit(1);
}

fs.mkdirSync(out, { recursive: true });
const addon = path.join(here, 'src', 'addon.c');
const args = [
  'cc', '-shared', '-O2', '-std=c11',
  '-Wall', '-Wextra', '-Wno-unused-parameter',
  '-I', nodeInclude,
  '-I', path.join(repo, 'sdk'),
  '-o', path.join(out, 'metacodes.node'),
  addon,
];
let generated = null;
if (process.platform === 'win32') {
  generated = fs.mkdtempSync(path.join(os.tmpdir(), 'metacodes-addon-'));
  fs.writeFileSync(path.join(generated, 'host_api.h'), hostApiHeader(fs.readFileSync(addon, 'utf8')));
  args.push('-target', addonFor.arch === process.arch ? 'native-windows-msvc' : `${manifest.target.architecture}-windows-msvc`, '-I', generated);
  if (addonFor.arch === 'arm64') args.push('-fdata-sections');
} else {
  args.push('-fPIC', '-pthread');
  if (process.platform === 'darwin') args.push('-Wl,-undefined,dynamic_lookup');
}
try {
  execFileSync(zig, args, { stdio: 'inherit' });
} finally {
  if (generated) fs.rmSync(generated, { recursive: true, force: true });
}
for (const name of ['addon.lib', 'metacodes.lib', 'metacodes.pdb']) fs.rmSync(path.join(out, name), { force: true });

fs.copyFileSync(path.join(repo, 'LICENSE'), path.join(out, 'metacodes-LICENSE'));

if (bundle) {
  const library = path.join(bundle, manifest.shared_library.path);
  fs.copyFileSync(library, path.join(out, path.basename(library)));
  for (const file of manifest.files) {
    if (path.posix.dirname(file.path) !== 'bin') continue;
    const name = path.posix.basename(file.path);
    fs.copyFileSync(path.join(bundle, 'bin', name), path.join(out, name));
    if (name === 'rg') fs.chmodSync(path.join(out, name), 0o755);
  }
}
console.log(out);
