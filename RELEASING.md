# Releasing

## What each branch releases

| Branch | Version and tag | npm tag | Default API | Who it's for |
|---|---|---|---|---|
| `dev` | `x.y.z-dev.N`, `vx.y.z-dev.N` | `dev` | `https://api-dev.viaveritas.app` | ViaVeritas's own development |
| `staging` | `x.y.z-rc.N`, `vx.y.z-rc.N` | `next` | `https://api-staging.viaveritas.app` | Release candidates, tried against staging |
| `main` | `x.y.z`, `vx.y.z` | `latest` | `https://api.viaveritas.app` | Everyone |

`x.y.z` is the `VERSION` file; `N` is the run number of the release. **Every language moves in lockstep**: one tag
releases JS, Kotlin, Swift and Dart at once, with the same version. An app can always pass its own base URL.

## How a release happens

1. **`release-tag.yml`** runs on every push to `dev` and `staging`, and by hand on `main` (Actions › Release tag › Run
   workflow, branch `main`). It works out the version (`scripts/release.mjs version`), stamps it and its channel into
   every language (`scripts/release.mjs stamp`: the JS packages, `kotlin/gradle.properties`, Swift's
   `Environment.swift`, the Dart pubspec, `environment.dart` and CHANGELOG), commits that on a detached commit that belongs to no
   branch, tags it `v<version>`, pushes the tag, and opens a GitHub release (a pre-release for `-dev` and `-rc`).
   The branches never carry a stamp: in the tree every package is `0.0.0-local` on the production channel.
2. **The tag is the Swift release**: Swift Package Manager builds the tagged commit as it is.
3. **`release-tag.yml` then starts the other release workflows on the tag** (`gh workflow run … --ref v<version>`), each
   building, testing and publishing exactly what the tag holds: `release-js.yml` (the minified files, npm),
   `release-kotlin.yml` (the jars, Maven Central once set up), `release-dart.yml` (pub.dev). Each first checks
   (`scripts/release.mjs tag-info`) that the tag's commit was stamped with the tag's version, so one run on anything
   else publishes nothing.

**No token is stored anywhere.** The tag is pushed, and the others started, with the run's own `GITHUB_TOKEN`: a tag
pushed with it starts no workflow by itself, but a `workflow_dispatch` it sends does. npm and pub.dev trust the run's
OIDC token, whose ref is the tag.

A failed publish can be run again from the Actions tab (Re-run jobs, or Run workflow with the tag as its ref): the tag
stays.

## What every release carries

The GitHub release of `v<version>` has, besides the source archives GitHub adds:

| File | What it is |
|---|---|
| `viaveritas.min.js` (and `.map`) | The JS SDK as a classic script: every export under the global `ViaVeritasSDK` |
| `viaveritas.min.mjs` (and `.map`) | The same as an ES module |
| `viaveritas-sdk-<version>.jar`, `-sources.jar`, `-javadoc.jar`, `.pom` | The Kotlin artifact, as Maven Central would serve it |
| `viaveritas-sdk-<version>-maven.zip` | All of the Kotlin files as a Maven repository, which Gradle can read with the dependencies |

The minified files are in the npm package too (`dist/`), so jsDelivr and unpkg serve them by version.

## Cutting a release

1. On `dev`, `VERSION` holds the version to release (semver: a breaking change bumps the major, a feature the minor).
   Every push to `dev` releases `-dev.N`.
2. Open a pull request `dev` → `staging` and merge it: an `-rc.N` follows. Try it against staging.
3. Open a pull request `staging` → `main` and merge it. Nothing is released yet.
4. Run "Release tag" on `main`: `v<VERSION>` is cut and published everywhere. It refuses a version already released.
5. On `dev`, bump `VERSION` to the next version.

A fix to a release goes the same way with the patch bumped.

## One-time setup

### GitHub

- **The workflows on `main`**: GitHub starts a `workflow_dispatch` only for a workflow its default branch has, so the
  release workflows must be merged into `main` before the first release (then each runs as the tag holds it).
- **Environments** (Settings › Environments): `npm`, `maven-central` and `pub.dev`, each with deployment tags limited
  to `v*`. Add required reviewers to approve each publish by hand.
- Push `dev` and `staging` once, made from `main`.

### npm (`release-js.yml`)

Trusted publishing (OIDC): no token is stored. npm checks that the run is this repository's `release-js.yml` in the `npm`
environment, and adds provenance (the package's page links to the run and the commit that built it).

1. An npm organization `viaveritasapp` owning the `@viaveritasapp` scope (npmjs.com › Add Organization, the free plan:
   public packages), with two-factor authentication required.
2. npm trusts a workflow only for a package that exists, so publish each once by hand from a maintainer's machine
   (`npm login`), then put the tree back:
   ```sh
   node scripts/release.mjs stamp 0.0.1-bootstrap.0 development
   cd js && npm ci && npm run build
   for p in sdk react; do npm publish --workspace packages/$p --tag bootstrap; done
   cd .. && git checkout -- .
   ```
3. On npmjs.com, for each of `@viaveritasapp/sdk` and `@viaveritasapp/react`: Settings › Trusted
   publishing › GitHub Actions: organization `ViaVeritasApp`, repository `sdks`, workflow `release-js.yml`, environment
   `npm`. Then Settings › Publishing access: "Require two-factor authentication and disallow tokens".

### Maven Central (`release-kotlin.yml`)

Optional: until the repository variable `MAVEN_CENTRAL` (Settings › Secrets and variables › Actions › Variables) is
`true`, the job is skipped and a release carries the Kotlin files on GitHub only. To turn it on:

1. An account on the [Central Portal](https://central.sonatype.com) and the namespace `app.viaveritas`, verified with
   the DNS TXT record the portal gives, on `viaveritas.app`.
2. A user token (Account › Generate User Token): its name and password are the secrets `MAVEN_CENTRAL_USERNAME` and
   `MAVEN_CENTRAL_PASSWORD` of the `maven-central` environment.
3. A GPG key that signs the artifacts, its public part sent to a key server
   (`gpg --keyserver keyserver.ubuntu.com --send-keys <id>`); its private part, ASCII-armoured
   (`gpg --export-secret-keys --armor <id>`), is `SIGNING_KEY`, its passphrase `SIGNING_KEY_PASSWORD`.
4. The variable `MAVEN_CENTRAL` set to `true`.

One artifact is published, `app.viaveritas:sdk` (the Gradle module `kotlin/sdk`). Releases go out at once
(`publishToMavenCentral(automaticRelease = true)`). Pre-releases (`-dev.N`, `-rc.N`) are releases on Central too:
permanent and public, as every version there is.

### Swift Package Manager

Nothing to set up: the tags are the releases. Swift Package Manager offers pre-releases only to an app that names one
(`exact: "0.1.0-rc.7"`).

### pub.dev (`release-dart.yml`)

Automated publishing (OIDC): no token is stored.

1. A verified publisher `viaveritas.app` on pub.dev (verified through Google Search Console for the domain).
2. Publish `viaveritas_sdk` once by hand (`dart pub login`), as for npm:
   ```sh
   node scripts/release.mjs stamp 0.0.1-bootstrap.0 development
   cd flutter && dart pub get
   (cd packages/viaveritas_sdk && dart pub publish)
   cd .. && git checkout -- .
   ```
   Then move it to the publisher (Admin › Transfer to publisher).
3. On the package, Admin › Automated publishing › Enable publishing from GitHub Actions: repository
   `ViaVeritasApp/sdks`, tag pattern `v{{version}}`, "Enable publishing from `workflow_dispatch` events" (the release
   is started that way), and "Require GitHub Actions environment" `pub.dev`.

## Versions in the code

| Language | Where a build's version and channel live |
|---|---|
| JS | each `package.json`'s version (and `@viaveritasapp/react`'s dependency on `@viaveritasapp/sdk`), `sdk/src/core/version.ts`, `sdk/src/core/environment.ts` |
| Kotlin | `kotlin/gradle.properties` (`VERSION_NAME`, `viaveritasChannel`), generated into `BuildInfo` at build |
| Swift | `swift/Sources/ViaVeritasSDK/Core/Environment.swift` (`channel`, `sdkVersion`) |
| Dart | `viaveritas_sdk/pubspec.yaml`'s version, `viaveritas_sdk/lib/src/core/environment.dart`, `viaveritas_sdk/CHANGELOG.md` |

A new place that holds the version or the channel gets its line in `scripts/release.mjs stamp`, which fails when a
pattern doesn't match exactly once.
