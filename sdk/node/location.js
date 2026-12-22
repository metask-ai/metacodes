'use strict';

const path = require('node:path');

function nativePaths() {
  const dir = path.join(__dirname, 'prebuilds', `${process.platform}-${process.arch}`);
  return { addonPath: path.join(dir, 'metacodes.node'), libDir: dir };
}

module.exports = { nativePaths };
