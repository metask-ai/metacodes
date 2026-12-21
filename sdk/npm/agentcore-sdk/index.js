'use strict';

const fs = require('node:fs');
const path = require('node:path');

const own = require('./package.json');

function resolve({ platform = process.platform, arch = process.arch } = {}) {
  const name = `${own.name}-${platform}-${arch}`;
  let packageJson;
  try {
    packageJson = require.resolve(`${name}/package.json`);
  } catch {
    throw new Error(`${own.name}: ${name} is not installed. npm installs it as an optional dependency on ${platform}-${arch}; for another platform run npm install --os=${platform} --cpu=${arch}`);
  }
  const { version } = JSON.parse(fs.readFileSync(packageJson, 'utf8'));
  if (version !== own.version) {
    throw new Error(`${own.name}: ${name}@${version} does not match ${own.name}@${own.version}`);
  }
  const root = path.join(path.dirname(packageJson), 'bundle');
  const manifest = JSON.parse(fs.readFileSync(path.join(root, 'manifest.json'), 'utf8'));
  return {
    root,
    manifest,
    target: manifest.target.id,
    includeDir: path.join(root, 'include'),
    libDir: path.join(root, 'lib'),
    sharedLibrary: path.join(root, manifest.shared_library.path),
  };
}

module.exports = { resolve };
