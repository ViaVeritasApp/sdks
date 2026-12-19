# Releasing

## What each branch releases

| Branch | Version and tag | npm tag | Default base URL | Who it's for |
|---|---|---|---|---|
| `dev` | `x.y.z-dev.N`, `vx.y.z-dev.N` | `dev` | `https://edge-dev.viaveritas.app` | ViaVeritas's own development |
| `staging` | `x.y.z-rc.N`, `vx.y.z-rc.N` | `next` | `https://edge-staging.viaveritas.app` | Release candidates, tried against staging |
| `main` (a tag `vx.y.z` pushed on it) | `x.y.z`, `vx.y.z` | `latest` | `https://edge.viaveritas.app` | Everyone |

`x.y.z` is the `VERSION` file; `N` is the run number of the release. **Every language moves in lockstep**: one tag
releases JS, Kotlin, Swift, Dart and Go at once, with the same version. An app can always pass its own base URL.

## How a release happens

1. **`release-tag.yml`** runs on every push to `dev` and `staging`, and when a tag `vx.y.z` is pushed. It works out the
   version (`scripts/release.mjs version`), stamps it and its channel into every language (`scripts/release.mjs stamp`:
   the JS packages, `kotlin/gradle.properties`, Swift's `Environment.swift`, the Dart pubspec, `environment.dart` and
   CHANGELOG, Go's `version.go`), commits that on a detached commit that belongs to no branch, tags it `v<version>` and
   `go/v<version>`, pushes both, and opens a GitHub release (a pre-release for `-dev` and `-rc`). The branches never
   carry a stamp: in the tree every package is `0.0.0-local` on the production channel.
   - **A pushed `vx.y.z`** must name a commit of `main` whose `VERSION` is `x.y.z`, or nothing is released. The run moves
     that tag onto the stamped commit it makes (a child of the one tagged), so for the minute the run takes it still
     names the unstamped commit, and a clone that fetched it then needs `git fetch --tags --force` to see it move.
     Re-running the run after the tag has moved carries on from there (the GitHub release, the publishes) without
     stamping again.
2. **The tags are the Swift and the Go releases**: Swift Package Manager builds the tagged commit as it is, and so does
   Go from `go/v<version>` (its module is in `go/`, and Go reads a module's versions from tags named after its folder).
3. **`release-tag.yml` then starts the other release workflows on the tag** (`gh workflow run … --ref v<version>`), each
   building, testing and publishing exactly what the tag holds: `release-js.yml` (the minified files, npm),
   `release-kotlin.yml` (the jars), `release-dart.yml` (pub.dev), `release-go.yml` (tests the module and asks the Go
   module proxy for it, so `go get` finds it at once). Each first checks
   (`scripts/release.mjs tag-info`) that the tag's commit was stamped with the tag's version, so one run on anything
   else publishes nothing.

**No token is stored anywhere.** The tag is pushed, and the others started, with the run's own `GITHUB_TOKEN`: a tag
pushed with it starts no workflow by itself (moving `vx.y.z` doesn't start `release-tag.yml` again), but a
`workflow_dispatch` it sends does. npm and pub.dev trust the run's OIDC token, whose ref is the tag. A tag ruleset that
blocks updating `v*` tags must let GitHub Actions through, or the move is refused.

A failed publish can be run again from the Actions tab (Re-run jobs, or Run workflow with the tag as its ref): the tag
stays.

## What every release carries

The GitHub release of `v<version>` has, besides the source archives GitHub adds:

| File | What it is |
|---|---|
| `viaveritas.min.js` (and `.map`) | The JS SDK as a classic script: every export under the global `ViaVeritasSDK` |
| `viaveritas.min.mjs` (and `.map`) | The same as an ES module |
| `viaveritas-sdk-<version>.jar`, `-sources.jar`, `-javadoc.jar`, `.pom` | The Kotlin artifact, as a Maven repository would serve it |
| `viaveritas-sdk-<version>-maven.zip` | All of the Kotlin files as a Maven repository, which Gradle can read with the dependencies |

The minified files are in the npm package too (`dist/`), so jsDelivr and unpkg serve them by version.

## Cutting a release

1. On `dev`, `VERSION` holds the version to release (semver: a breaking change bumps the major, a feature the minor).
   Every push to `dev` releases `-dev.N`.
2. Open a pull request `dev` → `staging` and merge it: an `-rc.N` follows. Try it against staging.
3. Open a pull request `staging` → `main` and merge it. Nothing is released yet.
4. Tag the merge on `main` and push the tag: `git tag v<VERSION> origin/main && git push origin v<VERSION>`. The
   release is cut and published everywhere. A tag that doesn't match `VERSION`, isn't on `main`, or names a version
   already released releases nothing.
5. On `dev`, bump `VERSION` to the next version.

A fix to a release goes the same way with the patch bumped.

## One-time setup

### GitHub

- **The workflows on `main`**: GitHub starts a `workflow_dispatch` only for a workflow its default branch has, so the
  release workflows must be merged into `main` before the first release (then each runs as the tag holds it).
- **Environments** (Settings › Environments): `npm` and `pub.dev`, each with deployment tags limited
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
   publishing › GitHub Actions: organization `ViaVeritasApp`, repository `sdks` (the name alone), workflow
   `release-js.yml` (the file name alone, no path), environment `npm`. Then Settings › Publishing access: "Require
   two-factor authentication and disallow tokens".

   Without it, or with a field that doesn't match the run, the publish signs its provenance and then fails with
   `404 Not Found - PUT https://registry.npmjs.org/@viaveritasapp%2fsdk`: npm found no publisher it trusts. Fix the
   settings and re-run the failed `npm` job.

### Kotlin (`release-kotlin.yml`)

Nothing to set up: the Kotlin artifact (`app.viaveritas:sdk`, the Gradle module `kotlin/sdk`) is attached to each GitHub
release, and published to no registry yet. Maven Central comes later; until then an app takes the release's files (see
`kotlin/README.md`).

### Swift Package Manager

Nothing to set up: the tags are the releases. Swift Package Manager offers pre-releases only to an app that names one
(`exact: "0.1.0-rc.7"`).

### Go (`release-go.yml`)

Nothing to set up: the tags `go/v<version>` are the releases, and the Go module proxy (proxy.golang.org, which
pkg.go.dev reads) fetches them from the repository. It fetches only a public repository: while this one is private,
`release-go.yml` warns, and an app needs `GOPRIVATE=github.com/ViaVeritasApp/*` and read access to it. `@latest` never
picks a pre-release; an app names one (`@v0.1.0-rc.7`).

### pub.dev (`release-dart.yml`)

Automated publishing (OIDC): no token is stored.

1. pub.dev takes a new package only from a person (a workflow is refused with "Only users are allowed to upload new
   packages"), so publish `viaveritas_sdk` once by hand. A version on pub.dev stays for good, so publish one a release
   tag already holds (its commit is stamped) rather than a bootstrap version:
   ```sh
   dart pub login                      # the Google account that will own the package
   git checkout v0.1.0-dev.5           # any release tag; the tree is left as it was
   cd flutter && dart pub get
   (cd packages/viaveritas_sdk && dart pub publish)
   cd .. && git switch -
   ```
2. Optionally, a verified publisher `viaveritas.app` (pub.dev › Create publisher, verified through Google Search
   Console for the domain), and the package moved to it (Admin › Transfer to publisher). Without one, the package shows
   the account that published it.
3. On the package, Admin › Automated publishing › Enable publishing from GitHub Actions: repository
   `ViaVeritasApp/sdks`, tag pattern `v{{version}}`, "Enable publishing from `workflow_dispatch` events" (the release
   is started that way), and "Require GitHub Actions environment" `pub.dev`. Every release after that publishes by
   itself.

## Versions in the code

| Language | Where a build's version and channel live |
|---|---|
| JS | each `package.json`'s version (and `@viaveritasapp/react`'s dependency on `@viaveritasapp/sdk`), `sdk/src/core/version.ts`, `sdk/src/core/environment.ts` |
| Kotlin | `kotlin/gradle.properties` (`VERSION_NAME`, `viaveritasChannel`), generated into `BuildInfo` at build |
| Swift | `swift/Sources/ViaVeritasSDK/Core/Environment.swift` (`channel`, `sdkVersion`) |
| Dart | `viaveritas_sdk/pubspec.yaml`'s version, `viaveritas_sdk/lib/src/core/environment.dart`, `viaveritas_sdk/CHANGELOG.md` |
| Go | `go/viaveritas/version.go` (`SDKVersion`, `Channel`) |

A new place that holds the version or the channel gets its line in `scripts/release.mjs stamp`, which fails when a
pattern doesn't match exactly once.
