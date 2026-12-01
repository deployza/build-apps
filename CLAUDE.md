# CLAUDE.md

Guidance for Claude Code when working in this repository.

Read the architecture docs first. `dz/project.yaml` names design-platform as a whole (the
factory's design) and its `build` area, which holds the Cloud Build, deploy and Terraform
architecture: `design-platform:docs/design/build/overview.md`, read with dz-context's
`read_file`.

## Standards and the check

This is an `ops` repo (`dz/project.yaml`): ai-harness's `ops-standards` rules (`OPS-`)
apply, with its general and security rules, and design-platform's `build` design rules
(`BLD-`), which it names under `designs:`. They cover secrets, cloud commands, installing and
shell scripts across the `Build/` repos; this file keeps only what's true of this repo.
**The check** is `bash check.sh` (`commands.build`): every shell script and
`maven-settings.xml` parse, `tests/publish-file-test.sh` runs `publish-file.sh`
against stubbed `gcloud`, `mvn` and `curl` and a local git origin,
`tests/publish-version-test.sh` runs `publish-version.sh` against stubbed `gcloud` and
`curl`, the bucket a local folder, and `tests/build-maven-test.sh` runs `build-maven.sh`
with and without `--app`, in a workspace under its temporary folder
(`BUILD_MAVEN_WORKSPACE`, for the test alone). It runs offline and
writes nothing outside a temporary folder it removes.

## What this repo is

**Shared Cloud Build logic for building WARs and Java libraries.** Other repos'
`cloudbuild.yaml` files `git clone` this repo and run its script — the build
steps live here once, not copied per project.

- `build-maven.sh` — configures `settings.xml` with a gcloud access token,
  computes the project version, configures GitHub credentials from Secret
  Manager (`deployza-github-fine-grained-token`, a fine-grained PAT with
  Contents:write), runs
  `mvn clean deploy`, then tags the source commit with the release version and
  pushes the tag to `github.com`. An app's pipeline passes `--app <app>`: after
  computing the version, it reads the groupId, artifactId and packaging the same way and
  runs `publish-version.sh` before `mvn clean deploy`, so the version is written only in
  `pom.xml` and every family's pipeline is the same line with its own name. A library's
  passes nothing, and runs as before.
- `publish-file.sh` — publishes a file Maven doesn't build (first, infra-helm's
  chart `.tgz`) with `mvn deploy:deploy-file`, under the coordinates it's given:
  `<file> <groupId>:<artifactId>:<version>:<type> <tag>`. A `-SNAPSHOT` goes to
  `private-snapshot-taiwan` every time, untagged; an `X.Y.Z` to
  `private-release-taiwan` once (BLD-29: same contents pass, others fail), then the
  commit is tagged `<tag>` and pushed with the PAT, never forced. Knows nothing of Helm.
  Self-contained, not sharing code with `build-maven.sh`; no secret goes on a command
  line. Each repository's URL comes from `maven-settings.xml`'s `<repository>` of that
  id: no URL is written in the script.
- `publish-version.sh` — publishes an app version (BLD-30), `versions/<app>/<version>/` in
  `gs://dz-builds-releases`, from the caller's `deploy/templates/`:
  `<app> <groupId>:<artifactId>:<version>[:<type>]`, called by `build-maven.sh --app`
  rather than by a pipeline. Runs before the artifact is
  published: a folder already there with other files fails, naming the version to bump, so
  nothing after it publishes; with the same files it passes, writing nothing. Writes
  `templates/` then `version.properties` (`artifact=<coordinates>`), a release and a
  `-SNAPSHOT` alike, once, through GCS's JSON API with `ifGenerationMatch=0`: it never
  overwrites or deletes an object. Tested offline by `tests/publish-version-test.sh`.
- `maven-settings.xml` — Artifact Registry Maven server auth; the
  `__ACCESS_TOKEN__` placeholder is replaced at build time.
- `docs/publish-a-snapshot.md` — the developers' guide: publishing a `-SNAPSHOT`
  from their own machine with their gcloud token, and naming it in a target. A
  laptop never uses `maven-settings.xml`.

## Gotchas

- This repo was renamed (`build-scripts` → `build-app-scripts` → `build-apps`).
  Callers (e.g. `build-parent-pom/cloudbuild.yaml`) clone
  `https://github.com/deployza/build-apps.git`, but two still clone
  `https://bitbucket.org/deployza/build-scripts.git`: `infra-zookeeper`'s and
  `deployza-spring-routing`'s `cloudbuild.yaml`. Changing them is up to their owners.
- Source is on GitHub via Cloud Build's Git connector (browser OAuth). The
  connector's token (`deployza-github-github-oauthtoken-f606bd` in `dz-builds`)
  is read-only and cannot push — pushing tags with it returns HTTP 403. So
  tagging uses a separate fine-grained PAT (Contents:write) stored in
  `deployza-github-fine-grained-token` (also in `dz-builds`). That PAT expires
  (≤1 year) and must be rotated.
- Secrets come from Secret Manager; never hardcode tokens here (OPS-01).
