#!/usr/bin/env node
// What a release is, and stamping it into every language's packages. Versions move in lockstep: `VERSION` holds the
// next x.y.z, and the branch being released decides the rest. See RELEASING.md.
//
//   node scripts/release.mjs version             (release-tag.yml)  version=…, channel=…, tag=… for $GITHUB_OUTPUT
//   node scripts/release.mjs stamp <version> <channel>
//   node scripts/release.mjs tag-info            (release-*.yml)    version=…, channel=…, npm_tag=…, from the tag built
//
// The Go module is in go/, so Go reads its versions from tags go/vX (release-tag.yml pushes one beside vX).
//
// dev      -> x.y.z-dev.N   channel development (api-dev.)      tag vx.y.z-dev.N   npm tag dev
// staging  -> x.y.z-rc.N    channel staging     (api-staging.)  tag vx.y.z-rc.N    npm tag next
// main     -> x.y.z         channel production  (api.)          tag vx.y.z         npm tag latest   (a tag vx.y.z pushed on main)

import {readFileSync, writeFileSync} from 'node:fs';
import {dirname, join} from 'node:path';
import {fileURLToPath} from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const CHANNELS = ['development', 'staging', 'production'];
const NPM_TAGS = {development: 'dev', staging: 'next', production: 'latest'};
const JS_PACKAGES = ['sdk', 'react'];

function fail(message) {
    console.error(`release: ${message}`);
    process.exit(1);
}

const read = (path) => readFileSync(join(root, path), 'utf8');
const write = (path, text) => writeFileSync(join(root, path), text);

/** Replaces exactly one match, or fails: a stamp that misses its line must never pass silently. */
function replaceOnce(path, pattern, replacement) {
    const before = read(path);
    const matches = before.match(new RegExp(pattern.source, `${pattern.flags.replace('g', '')}g`)) ?? [];
    if (matches.length !== 1) fail(`${path}: expected one match of ${pattern}, found ${matches.length}`);
    write(path, before.replace(pattern, replacement));
}

function base() {
    const value = read('VERSION').trim();
    if (!/^\d+\.\d+\.\d+$/.test(value)) fail(`VERSION should be x.y.z, not "${value}"`);
    return value;
}

function version() {
    const ref = process.env.GITHUB_REF ?? '';
    const run = process.env.GITHUB_RUN_NUMBER ?? '0';
    const x = base();
    const pushed = /^refs\/tags\/v(\d+\.\d+\.\d+)$/.exec(ref)?.[1];
    if (pushed && pushed !== x) fail(`the tag says ${pushed} but VERSION says ${x}: tag a commit whose VERSION is ${pushed}`);
    const release =
        ref === 'refs/heads/dev' ? {version: `${x}-dev.${run}`, channel: 'development'}
        : ref === 'refs/heads/staging' ? {version: `${x}-rc.${run}`, channel: 'staging'}
        : pushed ? {version: x, channel: 'production'}
        : fail(`nothing is released from "${ref}": only dev, staging and a tag vx.y.z on main`);
    return {...release, tag: `v${release.version}`};
}

/** The release a tag holds, checked against what its commit was stamped with. */
function tagInfo() {
    const ref = process.env.GITHUB_REF ?? '';
    if (!ref.startsWith('refs/tags/v')) fail(`not a release tag: "${ref}"`);
    const tagged = ref.slice('refs/tags/v'.length);
    const channel = /-dev\.\d+$/.test(tagged) ? 'development' : /-rc\.\d+$/.test(tagged) ? 'staging' : /^\d+\.\d+\.\d+$/.test(tagged) ? 'production' : fail(`"${tagged}" isn't a release version`);
    const stamped = JSON.parse(read('js/packages/sdk/package.json')).version;
    if (stamped !== tagged) fail(`the tag says ${tagged} but its commit is stamped ${stamped}: tags are made by release-tag.yml`);
    return {version: tagged, channel, npm_tag: NPM_TAGS[channel]};
}

function stamp(next, channel) {
    if (!next || !CHANNELS.includes(channel)) fail('stamp takes a version and a channel (development, staging, production)');

    // JS: every package's version, React's dependency on the SDK, and the SDK's version and channel.
    const names = JS_PACKAGES.map((it) => `@viaveritasapp/${it}`);
    for (const name of JS_PACKAGES) {
        const path = `js/packages/${name}/package.json`;
        const pkg = JSON.parse(read(path));
        pkg.version = next;
        for (const deps of [pkg.dependencies, pkg.peerDependencies]) for (const dep of Object.keys(deps ?? {})) if (names.includes(dep)) deps[dep] = next;
        write(path, `${JSON.stringify(pkg, null, 2)}\n`);
    }
    replaceOnce('js/packages/sdk/src/core/version.ts', /export const SDK_VERSION = '[^']*';/, `export const SDK_VERSION = '${next}';`);
    replaceOnce('js/packages/sdk/src/core/environment.ts', /export const CHANNEL: TChannel = '[a-z]+';/, `export const CHANNEL: TChannel = '${channel}';`);

    // Kotlin: gradle.properties, which the build turns into BuildInfo.
    replaceOnce('kotlin/gradle.properties', /^VERSION_NAME=.*$/m, `VERSION_NAME=${next}`);
    replaceOnce('kotlin/gradle.properties', /^viaveritasChannel=.*$/m, `viaveritasChannel=${channel}`);

    // Swift: the source itself, since Swift Package Manager builds the tag as it is.
    replaceOnce('swift/Sources/ViaVeritasSDK/Core/Environment.swift', /public static let channel = "[a-z]+"/, `public static let channel = "${channel}"`);
    replaceOnce('swift/Sources/ViaVeritasSDK/Core/Environment.swift', /public static let sdkVersion = "[^"]*"/, `public static let sdkVersion = "${next}"`);

    // Dart: the pubspec's version, the version and channel in the code, and the CHANGELOG, which pub.dev shows.
    replaceOnce('flutter/packages/viaveritas_sdk/pubspec.yaml', /^version: .*$/m, `version: ${next}`);
    replaceOnce('flutter/packages/viaveritas_sdk/lib/src/core/environment.dart', /const channel = '[a-z]+';/, `const channel = '${channel}';`);
    replaceOnce('flutter/packages/viaveritas_sdk/lib/src/core/environment.dart', /const sdkVersion = '[^']*';/, `const sdkVersion = '${next}';`);
    const changelog = 'flutter/packages/viaveritas_sdk/CHANGELOG.md';
    const log = read(changelog);
    if (!log.startsWith(`## ${next}\n`)) write(changelog, `## ${next}\n\nReleased from the ${channel} channel; see the repository for what it holds.\n\n${log}`);

    // Go: the source itself, since Go builds the module from its tag (go/v<version>) as it is.
    replaceOnce('go/viaveritas/version.go', /const SDKVersion = "[^"]*"/, `const SDKVersion = "${next}"`);
    replaceOnce('go/viaveritas/version.go', /const Channel = "[a-z]+"/, `const Channel = "${channel}"`);

    console.log(`stamped ${next} (${channel}) into js, kotlin, swift, dart and go`);
}

const [command, ...args] = process.argv.slice(2);
const print = (values) => Object.entries(values).forEach(([key, value]) => console.log(`${key}=${value}`));
if (command === 'version') print(version());
else if (command === 'tag-info') print(tagInfo());
else if (command === 'stamp') stamp(...args);
else fail('commands: version, tag-info, stamp <version> <channel>');
