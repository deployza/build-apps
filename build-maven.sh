#!/bin/bash
# Builds and publishes a Maven project, then tags the commit with its version (BLD-6).
#
#   ./build-apps/build-maven.sh [--app <app>]
#
# --app <app> is accepted and does nothing (since 2026-12-11), so the app pipelines that still
# pass it build unchanged: a build publishes its artifact alone, and the deployment team writes
# the app version, versions/<app>/<version>/, in build-releases (design-platform's decision
# "2026-12-11: Builds publish artifacts; the deployment team owns build-releases").
set -euo pipefail

# The build's workspace; BUILD_MAVEN_WORKSPACE is for tests/build-maven-test.sh only.
WS="${BUILD_MAVEN_WORKSPACE:-/workspace}"

APP=""
case "$#:${1:-}" in
  0:) ;;
  2:--app) APP="$2" ;;
  *) echo "usage: build-maven.sh [--app <app>]" >&2; exit 1 ;;
esac

# evaluate <expression>: the project's value for it, by Maven, with a time limit (GEN-10).
evaluate() {
  timeout 600 mvn -B help:evaluate -Dexpression="$1" -q -DforceStdout -s "$WS/.m2/settings.xml" </dev/null
}

# CONFIGURE MAVEN SETTINGS.XML
echo "***** configuring settings.xml"
mkdir -p "$WS/.m2"
# The token is substituted in bash, never on a command line (SEC-82); bash 5.2 reads & in
# a replacement as the match, so that's turned off.
ACCESS_TOKEN=$(gcloud auth print-access-token)
SETTINGS="$(<./build-apps/maven-settings.xml)"
shopt -u patsub_replacement 2>/dev/null || true
(umask 077 && printf '%s\n' "${SETTINGS//__ACCESS_TOKEN__/$ACCESS_TOKEN}" >"$WS/.m2/settings.xml")

# CONFIGURE VERSION.TXT
#Get build version and put in a file
echo "***** configuring version.txt"
VERSION=$(evaluate project.version)

echo "VERSION=$VERSION" >> "$WS/version.txt"

# --app: nothing to publish but the artifact (the header says why)
[ -z "$APP" ] || echo "***** --app $APP: the app version is the deployment team's, in build-releases; publishing the artifact alone"

# CONFIGURE GITHUB CREDENTIALS
echo "***** configuring .git-credentials"
# The connector's OAuth token (deployza-github-github-oauthtoken-f606bd) is read-only and
# cannot push. Use a fine-grained PAT with Contents:write for tagging instead.
GITHUB_TOKEN="$(gcloud secrets versions access latest --secret=deployza-github-fine-grained-token)"

# Configure the credential helper to use a file-backed store
git config --global credential.helper "store --file=$WS/.git-credentials"

# Add the credentials to the file
# The syntax is https://<username>:<token>@<host>
echo "https://x-access-token:${GITHUB_TOKEN}@github.com" > "$WS/.git-credentials"

# RUN MAVEN
echo "***** runing maven"
mvn -B -s "$WS/.m2/settings.xml" -Dmaven.repo.local="$WS/.m2" clean deploy

#TAG SOURCE CODE
echo "***** tagging source code"
source "$WS/version.txt"
git config user.email "cloudbuild@deployza.com"
git config user.name "Cloud Build"
git tag -a "${VERSION}" -m "Release ${VERSION}"
git push origin "${VERSION}" --force
