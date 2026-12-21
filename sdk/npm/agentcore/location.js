'use strict';

const fs = require('node:fs');
const path = require('node:path');

const own = require('./package.json');

function resolve({ platform = process.platform, arch = process.arch } = {}) {
  const name = `@metask-labs/agentcore-${platform}-${arch}`;
  if (name !== own.name && !own.optionalDependencies?.[name]) {
    throw new Error(`${own.name}: no build for ${platform}-${arch}`);
  }
  let packageJson;
  try {
    packageJson = require.resolve(name === own.name ? './package.json' : `${name}/package.json`);
  } catch {
    throw new Error(`${own.name}: ${name} is not installed. npm installs it as an optional dependency on ${platform}-${arch}; for another platform run npm install --os=${platform} --cpu=${arch}`);
  }
  const { version } = JSON.parse(fs.readFileSync(packageJson, 'utf8'));
  if (version !== own.version) {
    throw new Error(`${own.name}: ${name}@${version} does not match ${own.name}@${own.version}`);
  }
  const root = path.join(path.dirname(packageJson), 'bundle');
  const manifestPath = path.join(root, 'manifest.json');
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  return {
    root,
    package: name,
    version,
    manifest,
    target: manifest.target.id,
    manifestPath,
    addonPath: path.join(path.dirname(packageJson), 'prebuilds', `${platform}-${arch}`, 'metacodes.node'),
    includeDir: path.join(root, 'include'),
    libDir: path.join(root, 'lib'),
    binDir: path.join(root, 'bin'),
    bindingsDir: path.join(root, 'bindings'),
    sharedLibrary: path.join(root, manifest.shared_library.path),
  };
}

module.exports = { resolve, nativePaths: resolve };
