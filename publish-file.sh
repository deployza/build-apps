#!/bin/bash
# Publishes a file Maven doesn't build (a Helm chart's .tgz, say) to Artifact Registry's
# Maven repositories under the coordinates it's given, and tags a release (BLD-6, BLD-23,
# BLD-28, BLD-29). A pipeline's step runs it in maven-docker, from the caller's checkout in
# /workspace, with build-apps cloned beside it:
#
#   bash build-apps/publish-file.sh <file> <groupId>:<artifactId>:<version>:<type> <tag>
#
# The version alone picks the repository. X.Y.Z-SNAPSHOT: private-snapshot-taiwan, published
# every time, and not tagged. X.Y.Z: private-release-taiwan, published once. Each
# repository's URL is read from maven-settings.xml, the <repository> of that id. A release
# already published with the same contents (a tarball's files, unpacked; any other file,
# its bytes) isn't published again; with other contents, it fails. Then the commit is
# tagged <tag> and the tag pushed: a tag already on this commit passes, and one on another
# commit fails, before anything is published. Nothing is forced, moved or deleted. Any
# other version is refused.
#
# No secret is put on a command line (SEC-82) or printed (SEC-70): the access token is
# substituted in bash and given to curl on its stdin, and the PAT reaches git from the
# environment, through a credential helper.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_FILE=org.apache.maven.plugins:maven-deploy-plugin:3.1.3:deploy-file
PAT_SECRET=deployza-github-fine-grained-token
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

die() { echo "publish-file: $*" >&2; exit 1; }

# run <seconds> <command> [<arg>...]: runs it with a time limit, its stdin closed (GEN-10).
run() {
  local secs="$1"
  shift
  timeout "$secs" "$@" </dev/null
}

# repo_url <id>: the <url> of the one <repository> whose <id> is <id> in maven-settings.xml,
# where the repositories' URLs are written, so none is written here.
repo_url() {
  local url
  url="$(awk -v id="$1" '
    /<repository>/ { inrepo = 1; rid = ""; rurl = "" }
    inrepo && match($0, /<id>[^<]*<\/id>/) { rid = substr($0, RSTART + 4, RLENGTH - 9) }
    inrepo && match($0, /<url>[^<]*<\/url>/) { rurl = substr($0, RSTART + 5, RLENGTH - 11) }
    /<\/repository>/ { if (rid == id) { n++; found = rurl }; inrepo = 0 }
    END { if (n == 1) print found }' "$HERE/maven-settings.xml")" ||
    die "could not read $HERE/maven-settings.xml"
  [[ "$url" =~ ^https://[^[:space:]]+$ ]] ||
    die "maven-settings.xml has no one <repository> $1 with an https <url>"
  printf '%s' "${url%/}"
}

# write_settings <file>: maven-settings.xml with the build's gcloud access token, into
# ACCESS_TOKEN, in place of __ACCESS_TOKEN__ (BLD-5), readable by its owner alone.
write_settings() {
  local settings
  ACCESS_TOKEN="$(run 60 gcloud auth print-access-token)" || die "gcloud gave no access token"
  [ -n "$ACCESS_TOKEN" ] || die "gcloud gave no access token"
  settings="$(<"$HERE/maven-settings.xml")"
  # bash 5.2 reads & in a replacement as the match; a token is taken as it is.
  shopt -u patsub_replacement 2>/dev/null || true
  (umask 077 && printf '%s\n' "${settings//__ACCESS_TOKEN__/$ACCESS_TOKEN}" >"$1")
}

# load_pat: the fine-grained PAT (BLD-3), exported as GITHUB_PAT for git_pat's helper.
load_pat() {
  GITHUB_PAT="$(run 60 gcloud secrets versions access latest --secret="$PAT_SECRET")" ||
    die "could not read the secret $PAT_SECRET"
  [ -n "$GITHUB_PAT" ] || die "the secret $PAT_SECRET is empty"
  export GITHUB_PAT
}

# git_pat <seconds> <git argument>...: git as Cloud Build, signing in to github.com with
# the PAT from the environment, so it's never on a command line or on disk.
git_pat() {
  local secs="$1"
  shift
  GIT_TERMINAL_PROMPT=0 run "$secs" git \
    -c credential.helper= \
    -c 'credential.helper=!f() { if [ "$1" = get ]; then printf "username=x-access-token\npassword=%s\n" "$GITHUB_PAT"; fi; }; f' \
    -c user.name="Cloud Build" -c user.email=cloudbuild@deployza.com \
    "$@"
}

[ "$#" -eq 3 ] || die "usage: publish-file.sh <file> <groupId>:<artifactId>:<version>:<type> <tag>"
FILE="$1"
TAG="$3"
IFS=: read -r GROUP ARTIFACT VERSION TYPE EXTRA <<<"$2"
[ -f "$FILE" ] || die "no file $FILE"
[[ -z "$EXTRA" && "$GROUP" =~ $NAME_RE && "$ARTIFACT" =~ $NAME_RE && "$TYPE" =~ $NAME_RE ]] ||
  die "the coordinates are not <groupId>:<artifactId>:<version>:<type>: $2"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-SNAPSHOT)?$ ]] ||
  die "the version is not X.Y.Z or X.Y.Z-SNAPSHOT: $VERSION"
[[ "$TAG" =~ $NAME_RE ]] && git check-ref-format "refs/tags/$TAG" || die "not a tag name: $TAG"
COORDS="$GROUP:$ARTIFACT:$VERSION:$TYPE"
if [[ "$VERSION" == *-SNAPSHOT ]]; then REPO=private-snapshot-taiwan; else REPO=private-release-taiwan; fi
REPO_URL="$(repo_url "$REPO")"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/publish-file.XXXXXX")"
trap 'rm -rf "$WORK" || echo "publish-file: could not remove $WORK" >&2' EXIT

# deploy: deploy:deploy-file to REPO, which makes the POM from the coordinates.
deploy() {
  echo "***** publishing $COORDS to $REPO"
  run 900 mvn -B -s "$WORK/settings.xml" -Dmaven.repo.local="$WORK/m2" "$DEPLOY_FILE" \
    -Dfile="$FILE" -DgroupId="$GROUP" -DartifactId="$ARTIFACT" -Dversion="$VERSION" \
    -Dpackaging="$TYPE" -DgeneratePom=true -DrepositoryId="$REPO" -Durl="$REPO_URL"
}

# fetch_release: downloads the published release to $WORK/published; 1 if there's none.
fetch_release() {
  local url="$REPO_URL/${GROUP//.//}/$ARTIFACT/$VERSION/$ARTIFACT-$VERSION.$TYPE"
  local status
  # The token goes by curl's config on stdin, never its arguments (SEC-82).
  status="$(printf 'user = "oauth2accesstoken:%s"\n' "$ACCESS_TOKEN" |
    timeout 300 curl -sS --config - --max-time 240 --retry 3 \
      -o "$WORK/published" -w '%{http_code}' "$url")" || die "could not read $url"
  case "$status" in
    200) return 0 ;;
    404) return 1 ;;
    *) die "reading $url answered HTTP $status" ;;
  esac
}

# unpack <tarball> <folder>: its files, refusing a link (GEN-15).
unpack() {
  local links
  mkdir "$2" || die "could not make $2"
  run 120 tar -xzf "$1" -C "$2" || die "could not unpack $1"
  links="$(run 60 find "$2" -type l)" || die "could not list $2"
  [ -z "$links" ] || die "$1 holds a link, which isn't compared"
}

# same_contents: whether $FILE has the published release's contents.
same_contents() {
  local rc=0
  case "$TYPE" in
    tgz | tar.gz)
      unpack "$FILE" "$WORK/mine"
      unpack "$WORK/published" "$WORK/published.d"
      run 120 diff -rq "$WORK/published.d" "$WORK/mine" || rc=$?
      ;;
    *) run 120 cmp -s "$WORK/published" "$FILE" || rc=$? ;;
  esac
  [ "$rc" -le 1 ] || die "could not compare $FILE with the published $COORDS"
  return "$rc"
}

# remote_tag: the commit TAG names on origin (an annotated tag's, peeled), or nothing.
remote_tag() {
  local refs
  refs="$(git_pat 120 ls-remote --tags origin)" || die "could not list origin's tags"
  awk -v t="refs/tags/$TAG" '$2 == t { c = $1 } $2 == t "^{}" { p = $1 }
    END { print (p != "" ? p : c) }' <<<"$refs"
}

# push_tag: tags HEAD with TAG and pushes it, unless origin's TAG is already on HEAD.
push_tag() {
  local mine
  [ "$REMOTE_TAG" != "$HEAD" ] || { echo "***** $TAG is already on this commit"; return 0; }
  mine="$(run 30 git rev-parse -q --verify "refs/tags/$TAG^{commit}" || true)"
  [ -z "$mine" ] || [ "$mine" = "$HEAD" ] || die "the local tag $TAG is on $mine, not $HEAD"
  [ -n "$mine" ] || git_pat 30 tag -a "$TAG" -m "Release $TAG" "$HEAD"
  echo "***** pushing the tag $TAG"
  git_pat 300 push origin "refs/tags/$TAG"
}

echo "***** configuring settings.xml"
write_settings "$WORK/settings.xml"

if [[ "$VERSION" == *-SNAPSHOT ]]; then
  deploy
  echo "***** published $COORDS; a snapshot isn't tagged"
  exit 0
fi

load_pat
HEAD="$(run 30 git rev-parse --verify "HEAD^{commit}")"
REMOTE_TAG="$(remote_tag)"
[ -z "$REMOTE_TAG" ] || [ "$REMOTE_TAG" = "$HEAD" ] ||
  die "the tag $TAG is on $REMOTE_TAG, not this commit $HEAD: bump the version past $VERSION"

if ! fetch_release; then
  deploy
elif same_contents; then
  echo "***** $COORDS is already published with the same contents; not publishing it again"
else
  die "$COORDS is already published with other contents: bump the version past $VERSION"
fi
push_tag
echo "***** published and tagged $COORDS as $TAG"
