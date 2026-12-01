#!/bin/bash
# Publishes an app version, versions/<app>/<version>/ in the release bucket, from the app's
# deploy/templates/ (BLD-6, BLD-25, BLD-30). A pipeline runs it in maven-docker, from the
# app's checkout in /workspace with build-apps cloned beside it, before the artifact is
# published, and stops the build if it fails:
#
#   bash build-apps/publish-version.sh <app> <groupId>:<artifactId>:<version>[:<type>]
#
# The folder is version.properties, artifact=<the coordinates>, and templates/, the files of
# deploy/templates/ as they are. A release and a -SNAPSHOT alike are written once: a folder
# already published with the same files passes, writing nothing; with other files, or other
# files than these, it fails, naming the version to bump, so nothing after it publishes. A
# folder left part-written (no version.properties, which goes last) is finished if what's
# there matches. Every object is created with ifGenerationMatch=0, so none in versions/ is
# ever overwritten; none is deleted.
#
# The access token goes to curl on its stdin, never on a command line (SEC-82), nor printed.
set -euo pipefail

BUCKET=dz-builds-releases
GCS=https://storage.googleapis.com
TEMPLATES=deploy/templates
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
FILE_RE='\.?[A-Za-z0-9][A-Za-z0-9._-]*'   # a template's name: .env too

die() { echo "publish-version: $*" >&2; exit 1; }

# run <seconds> <command> [<arg>...]: runs it with a time limit, its stdin closed (GEN-10).
run() {
  local secs="$1"
  shift
  timeout "$secs" "$@" </dev/null
}

# gcs <out file> <curl argument>...: a call to the bucket's JSON API, its status printed.
# The token goes by curl's config on stdin (SEC-82).
gcs() {
  local out="$1"
  shift
  printf 'header = "Authorization: Bearer %s"\n' "$ACCESS_TOKEN" |
    timeout 300 curl -sS --config - --max-time 240 --retry 3 -o "$out" -w '%{http_code}' "$@"
}

[ "$#" -eq 2 ] || die "usage: publish-version.sh <app> <groupId>:<artifactId>:<version>[:<type>]"
APP="$1"
COORDS="$2"
IFS=: read -r GROUP ARTIFACT VERSION TYPE EXTRA <<<"$COORDS"
[[ "$APP" =~ $NAME_RE ]] || die "not an app name: $APP"
# valid_coords: three or four parts, each a plain name; the version is checked below.
valid_coords() {
  [[ -z "$EXTRA" && "$GROUP" =~ $NAME_RE && "$ARTIFACT" =~ $NAME_RE ]] || return 1
  [[ "$COORDS" != *:*:*:* || "$TYPE" =~ $NAME_RE ]]
}
valid_coords || die "the coordinates are not <groupId>:<artifactId>:<version>[:<type>]: $COORDS"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)*(-SNAPSHOT)?$ ]] ||
  die "the version is not X.Y[.Z] or X.Y[.Z]-SNAPSHOT: $VERSION"
PREFIX="versions/$APP/$VERSION/"
FOLDER="gs://$BUCKET/$PREFIX"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/publish-version.XXXXXX")"
trap 'rm -rf "$WORK" || echo "publish-version: could not remove $WORK" >&2' EXIT

# stage: the folder to publish, in $WORK/mine, its templates' names in $WORK/mine.names:
# templates/ is deploy/templates/'s files, each a plain file with a plain name, .env too; a
# subfolder or a link is refused (GEN-15).
stage() {
  local f name
  : >"$WORK/mine.names"
  [ -d "$TEMPLATES" ] && [ ! -L "$TEMPLATES" ] || die "no folder $TEMPLATES in $(pwd)"
  mkdir -p "$WORK/mine/templates"
  for f in "$TEMPLATES"/* "$TEMPLATES"/.[!.]*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    name="${f##*/}"
    [[ "$name" =~ ^$FILE_RE$ ]] || die "$f: a template's name is letters, digits, '.', '_' and '-'"
    [ -f "$f" ] && [ ! -L "$f" ] || die "$f is not a plain file: templates are files, as they are"
    cp "$f" "$WORK/mine/templates/$name"
    echo "templates/$name" >>"$WORK/mine.names"
  done
  [ -s "$WORK/mine.names" ] || die "$TEMPLATES has no file"
  printf 'artifact=%s\n' "$COORDS" >"$WORK/mine/version.properties"
}

# list: each object's name under PREFIX, less the prefix, into $WORK/names. Names are checked
# to be what a version holds, so they need no unescaping.
list() {
  local status name
  status="$(gcs "$WORK/list.json" -G "$GCS/storage/v1/b/$BUCKET/o" \
    --data-urlencode "prefix=$PREFIX" --data-urlencode 'fields=items(name),nextPageToken')" ||
    die "could not list $FOLDER"
  [ "$status" = 200 ] || die "listing $FOLDER answered HTTP $status"
  ! grep -q nextPageToken "$WORK/list.json" || die "$FOLDER holds too many objects to be a version"
  : >"$WORK/names"
  while IFS= read -r name; do
    name="${name#"$PREFIX"}"
    [[ "$name" == version.properties || "$name" =~ ^templates/$FILE_RE$ ]] ||
      die "$FOLDER holds $name, which a version doesn't: fix it by hand, or bump the version"
    echo "$name" >>"$WORK/names"
  done < <(grep -oE '"name": *"[^"]*"' "$WORK/list.json" | sed -E 's/^"name": *"(.*)"$/\1/')
}

# fetch <name>: the published object PREFIX<name>, into $WORK/published/<name>.
fetch() {
  local status
  mkdir -p "$WORK/published/templates"
  status="$(gcs "$WORK/published/$1" "$GCS/storage/v1/b/$BUCKET/o/${PREFIX//\//%2F}${1//\//%2F}?alt=media")" ||
    die "could not read $FOLDER$1"
  [ "$status" = 200 ] || die "reading $FOLDER$1 answered HTTP $status"
}

# differs <name>: whether the published <name> isn't mine, byte for byte.
differs() {
  [ -f "$WORK/mine/$1" ] || return 0
  local rc=0
  run 60 cmp -s "$WORK/mine/$1" "$WORK/published/$1" || rc=$?
  [ "$rc" -le 1 ] || die "could not compare $1 with $FOLDER$1"
  [ "$rc" = 1 ]
}

bump() { die "$FOLDER is already published with other files ($1): bump the version past $VERSION"; }

# create <name>: uploads mine as PREFIX<name>, only if no such object exists. One that
# appeared since the listing (a build beside this one) passes if it's the same.
create() {
  local status
  status="$(gcs "$WORK/upload.json" -X POST -H 'Content-Type: application/octet-stream' \
    --data-binary "@$WORK/mine/$1" "$GCS/upload/storage/v1/b/$BUCKET/o?uploadType=media&ifGenerationMatch=0&name=${PREFIX//\//%2F}${1//\//%2F}")" ||
    die "could not write $FOLDER$1"
  case "$status" in
    200) echo "***** wrote $FOLDER$1" ;;
    412)
      fetch "$1"
      ! differs "$1" || bump "$1"
      echo "***** $FOLDER$1 is already there"
      ;;
    *) die "writing $FOLDER$1 answered HTTP $status" ;;
  esac
}

stage
echo "***** reading $FOLDER"
ACCESS_TOKEN="$(run 60 gcloud auth print-access-token)" || die "gcloud gave no access token"
[ -n "$ACCESS_TOKEN" ] || die "gcloud gave no access token"
list

# What's published must be mine, file for file; a complete folder must have all of mine.
while IFS= read -r name; do
  fetch "$name"
  ! differs "$name" || bump "$name"
done <"$WORK/names"
if grep -qxF version.properties "$WORK/names"; then
  while IFS= read -r name; do
    grep -qxF "$name" "$WORK/names" || bump "$name"
  done <"$WORK/mine.names"
  echo "***** $FOLDER is already published with these files; writing nothing"
  exit 0
fi

# Templates first, version.properties last: a folder with it is complete.
while IFS= read -r name; do
  grep -qxF "$name" "$WORK/names" || create "$name"
done <"$WORK/mine.names"
create version.properties
echo "***** published $FOLDER for $COORDS"
