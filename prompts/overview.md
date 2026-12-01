# build-apps

## What it does

The shared Cloud Build logic that builds WARs and Java libraries, kept once here rather
than copied into each project: `build-maven.sh` configures Maven's `settings.xml` with the
build's gcloud access token, computes the version, runs `mvn clean deploy`, then tags the
source commit with the release version and pushes the tag to GitHub.
`publish-file.sh` publishes a file Maven doesn't build, first a Helm chart's `.tgz`, under
the coordinates it's given: a `-SNAPSHOT` every time, a release once (the same contents
pass, others fail), then tags the release's commit. `publish-version.sh` publishes an
app's version to the release bucket, `gs://dz-builds-releases`, from its `deploy/templates/`,
before its artifact is published: once, and a build whose templates differ from the
version's stops, naming the version to bump. An app's pipeline runs it through
`build-maven.sh --app <app>`. `maven-settings.xml` is the Artifact
Registry server auth, its token substituted at build time.

## Where it runs

In Cloud Build, in the `maven-docker` image: each Java project's `cloudbuild.yaml` clones
this repo and runs `build-maven.sh` (`build-parent-pom`'s does); infra-helm's runs
`publish-file.sh`, after packaging a chart. Cloud Build alone publishes
releases; a developer publishes a `-SNAPSHOT` from their own machine, as
`docs/publish-a-snapshot.md` says.

## How it fits

It is the build step in design-platform's `build` area. It publishes WARs and libraries to
Artifact Registry: `build-ops` installs the WARs on a host, and other projects' builds use
the libraries. It publishes the Helm charts too, as `com.deployza.charts:<chart>:<version>:tgz`,
which infra-zookeeper installs.
