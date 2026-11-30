#!/bin/bash
# publish-file.sh's release and snapshot logic, offline, run by check.sh. gcloud, mvn, curl
# and timeout are stubs, the registry a folder; git is real, with a bare repository as
# origin and no user or system config. It writes only under its own temporary folder,
# removed on exit.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/publish-file-test.XXXXXX")"
trap 'rm -rf "$T" || echo "publish-file-test: could not remove $T" >&2' EXIT
mkdir "$T/bin" "$T/ar" "$T/home" "$T/build-apps" "$T/no-url"
: >"$T/gitconfig"

# The script runs beside a copy of maven-settings.xml whose URLs name a fake host, so a
# deploy or download that reaches it took its URL from the settings. In no-url's copy,
# the snapshot repository has no <url>.
AR=https://ar.example.invalid/maven
for d in build-apps no-url; do cp "$REPO_DIR/publish-file.sh" "$T/$d/"; done
sed "s#https://asia-east1-maven.pkg.dev/dz-builds#$AR#" "$REPO_DIR/maven-settings.xml" \
  >"$T/build-apps/maven-settings.xml"
sed '/<url>.*private-snapshot-taiwan<\/url>/d' "$T/build-apps/maven-settings.xml" \
  >"$T/no-url/maven-settings.xml"
SCRIPT="$T/build-apps/publish-file.sh"

export PATH="$T/bin:$PATH" FAKE_AR="$T/ar" CALLS="$T/calls" HOME="$T/home"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

cat >"$T/bin/timeout" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
cat >"$T/bin/gcloud" <<'EOF'
#!/bin/bash
case "$1 $2" in
  "auth print-access-token") echo fake-access-token ;;
  "secrets versions") echo fake-pat ;;
  *) echo "gcloud stub: $*" >&2; exit 2 ;;
esac
EOF
# mvn: checks the settings carry the token, and stores the file under its coordinates.
cat >"$T/bin/mvn" <<'EOF'
#!/bin/bash
prev=""
for a in "$@"; do
  case "$a" in
    -Dfile=*) file="${a#*=}" ;;
    -DgroupId=*) g="${a#*=}" ;;
    -DartifactId=*) art="${a#*=}" ;;
    -Dversion=*) v="${a#*=}" ;;
    -Dpackaging=*) t="${a#*=}" ;;
    -Durl=*) url="${a#*=}"; repo="${url##*/}" ;;
  esac
  [ "$prev" = -s ] && settings="$a"
  prev="$a"
done
grep -q fake-access-token "$settings" && ! grep -q __ACCESS_TOKEN__ "$settings" ||
  { echo "mvn stub: the settings have no token" >&2; exit 3; }
dir="$FAKE_AR/$repo/${g//.//}/$art/$v"
mkdir -p "$dir" && cp "$file" "$dir/$art-$v.$t"
echo "deploy $url $g:$art:$v:$t" >>"$CALLS"
EOF
# curl: serves the registry folder, or FAKE_STATUS; the token must come on stdin.
cat >"$T/bin/curl" <<'EOF'
#!/bin/bash
grep -q 'oauth2accesstoken:fake-access-token' || { echo "curl stub: no token" >&2; exit 3; }
while [ "$#" -gt 1 ]; do [ "$1" = -o ] && out="$2"; shift; done
case "$1" in
  https://ar.example.invalid/maven/*) path="$FAKE_AR/${1#https://ar.example.invalid/maven/}" ;;
  *) echo "curl stub: not the settings' host: $1" >&2; exit 3 ;;
esac
if [ -n "${FAKE_STATUS:-}" ]; then printf '%s' "$FAKE_STATUS"
elif [ -f "$path" ]; then cp "$path" "$out" && printf 200
else printf 404; fi
EOF
chmod +x "$T/bin/"*

git -c init.defaultBranch=main init -q --bare "$T/origin.git"
git clone -q "$T/origin.git" "$T/work" 2>/dev/null
cd "$T/work"
git commit -q --allow-empty -m first
git push -q origin HEAD:main

failures=0
check() { # <what> <command>...: the command must succeed
  local what="$1"
  shift
  if "$@"; then echo "ok: $what"; else echo "FAIL: $what" >&2; failures=$((failures + 1)); fi
}
# run <exit status wanted> <publish-file.sh's arguments>...: its output in $T/out.
run() {
  local want="$1" rc=0
  shift
  : >"$CALLS"
  bash "$SCRIPT" "$@" >"$T/out" 2>&1 || rc=$?
  cat "$T/out" >>"$T/all-out"
  [ "$rc" = "$want" ] || { echo "exit $rc, not $want:" >&2; cat "$T/out" >&2; return 1; }
}
# deploys <count> [<repository>]: count deploys, each to the settings' URL for it.
deploys() { [ "$(grep -c . "$CALLS")" = "$1" ] && { [ "$1" = 0 ] || grep -q "deploy $AR/$2 " "$CALLS"; }; }
origin_tag() { git --git-dir="$T/origin.git" rev-parse -q --verify "refs/tags/$1^{commit}"; }
# chart <tgz> <values> <mtime>: a chart folder, packed, with its files' mtime set.
chart() {
  rm -rf "$T/c" && mkdir -p "$T/c/demo"
  printf 'name: demo\n' >"$T/c/demo/Chart.yaml"
  printf '%s\n' "$2" >"$T/c/demo/values.yaml"
  touch -t "$3" "$T/c/demo/Chart.yaml" "$T/c/demo/values.yaml"
  tar -czf "$1" -C "$T/c" demo
}
G=com.deployza.charts

chart "$T/a.tgz" "replicas: 1" 202601010000
check "a snapshot is published" run 0 "$T/a.tgz" "$G:demo:0.1.0-SNAPSHOT:tgz" demo-0.1.0-SNAPSHOT
check "  to the snapshot repository" deploys 1 private-snapshot-taiwan
check "a snapshot is published again" run 0 "$T/a.tgz" "$G:demo:0.1.0-SNAPSHOT:tgz" demo-0.1.0-SNAPSHOT
check "  and again" deploys 1 private-snapshot-taiwan
check "  and isn't tagged" test -z "$(git --git-dir="$T/origin.git" tag)"

check "a new release is published" run 0 "$T/a.tgz" "$G:demo:0.1.0:tgz" demo-0.1.0
check "  to the release repository" deploys 1 private-release-taiwan
check "  and tagged on this commit" test "$(origin_tag demo-0.1.0)" = "$(git rev-parse HEAD)"

chart "$T/a2.tgz" "replicas: 1" 202602020000
check "  repacked, its bytes differ" sh -c '! cmp -s "$1" "$2"' - "$T/a.tgz" "$T/a2.tgz"
check "a re-run with the same files passes" run 0 "$T/a2.tgz" "$G:demo:0.1.0:tgz" demo-0.1.0
check "  and publishes nothing" deploys 0

mkdir -p "$T/ar/private-release-taiwan/com/deployza/charts/demo/0.2.0"
cp "$T/a.tgz" "$T/ar/private-release-taiwan/com/deployza/charts/demo/0.2.0/demo-0.2.0.tgz"
check "a release published but not tagged passes" run 0 "$T/a2.tgz" "$G:demo:0.2.0:tgz" demo-0.2.0
check "  without publishing it again" deploys 0
check "  and is tagged" test "$(origin_tag demo-0.2.0)" = "$(git rev-parse HEAD)"

chart "$T/b.tgz" "replicas: 2" 202601010000
check "a release with other files fails" run 1 "$T/b.tgz" "$G:demo:0.1.0:tgz" demo-0.1.0
check "  naming the version to bump" grep -q "bump the version past 0.1.0" "$T/out"
check "  and publishes nothing" deploys 0

before="$(origin_tag demo-0.1.0)"
git commit -q --allow-empty -m second
check "a release tagged on another commit fails" run 1 "$T/a.tgz" "$G:demo:0.1.0:tgz" demo-0.1.0
check "  and publishes nothing" deploys 0
check "  and the tag stays" test "$(origin_tag demo-0.1.0)" = "$before"

printf 'one' >"$T/f1.bin" && printf 'two' >"$T/f2.bin"
check "a release of another type is published" run 0 "$T/f1.bin" "com.deployza:f:1.0.0:bin" f-1.0.0
check "the same bytes pass" run 0 "$T/f1.bin" "com.deployza:f:1.0.0:bin" f-1.0.0
check "other bytes fail" run 1 "$T/f2.bin" "com.deployza:f:1.0.0:bin" f-1.0.0

export FAKE_STATUS=500
check "a registry error fails" run 1 "$T/a.tgz" "$G:demo:0.3.0:tgz" demo-0.3.0
unset FAKE_STATUS
check "  and publishes nothing" deploys 0
check "a version not X.Y.Z fails" run 1 "$T/a.tgz" "$G:demo:0.1:tgz" demo-0.1
check "  before it publishes" deploys 0
check "a bad tag name fails" run 1 "$T/a.tgz" "$G:demo:0.4.0:tgz" "demo..0.4.0"
SCRIPT="$T/no-url/publish-file.sh"
check "a repository with no <url> in the settings fails" \
  run 1 "$T/a.tgz" "$G:demo:0.5.0-SNAPSHOT:tgz" demo-0.5.0-SNAPSHOT
check "  naming it" grep -q "no one <repository> private-snapshot-taiwan" "$T/out"
check "  before it publishes" deploys 0
SCRIPT="$T/build-apps/publish-file.sh"
check "no secret is printed" sh -c '! grep -qE "fake-access-token|fake-pat" "$1"' - "$T/all-out"

[ "$failures" = 0 ] || { echo "publish-file-test: $failures failed" >&2; exit 1; }
