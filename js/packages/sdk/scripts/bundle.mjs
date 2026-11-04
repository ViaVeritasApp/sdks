// The SDK as one minified file, for a page that loads it from a <script> tag rather than a bundler: attached to every
// GitHub release and shipped in the npm package (so jsDelivr and unpkg serve it too).
//
//   dist/viaveritas.min.js    a classic script: every export under the global `ViaVeritasSDK`
//   dist/viaveritas.min.mjs   an ES module, for <script type="module"> and import()

import {build} from 'esbuild';
import {readFileSync} from 'node:fs';
import {dirname, join} from 'node:path';
import {fileURLToPath} from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const {version} = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));

const shared = {
    entryPoints: [join(root, 'src/index.ts')],
    bundle: true,
    minify: true,
    sourcemap: true,
    // Browsers from 2020 on; private fields and `??` are lowered for them.
    target: ['es2019'],
    platform: 'browser',
    legalComments: 'none',
    banner: {js: `/*! @viaveritasapp/sdk ${version} | MIT | https://github.com/ViaVeritasApp/sdks */`},
    logLevel: 'warning',
};

await Promise.all([
    build({...shared, format: 'iife', globalName: 'ViaVeritasSDK', outfile: join(root, 'dist/viaveritas.min.js')}),
    build({...shared, format: 'esm', outfile: join(root, 'dist/viaveritas.min.mjs')}),
]);
