#!/bin/bash
# build-maven.sh's --app, offline, run by check.sh: publish-version.sh runs before mvn deploy,
# with the project's coordinates, and its failure stops the build before anything is
# published. gcloud, mvn and timeout are stubs, and publish-version.sh a fake that logs its
# arguments (tests/publish-version-test.sh tests the real one); git is real, with a bare
# repository as origin and no user or system config. It writes only under its own temporary
# folder, removed on exit.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/build-maven-test.XXXXXX")"
trap 'rm -rf "$T" || echo "build-maven-test: could not remove $T" >&2' EXIT
mkdir "$T/bin" "$T/home"
: >"$T/gitconfig"
export PATH="$T/bin:$PATH" CALLS="$T/calls" HOME="$T/home"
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
# mvn: help:evaluate answers family-auth's coordinates; anything else is the deploy.
cat >"$T/bin/mvn" <<'EOF'
#!/bin/bash
prev=""
for a in "$@"; do
  [ "$prev" = -s ] && settings="$a"
  case "$a" in -Dexpression=*) expr="${a#*=}" ;; esac
  prev="$a"
done
grep -q fake-access-token "$settings" && ! grep -q __ACCESS_TOKEN__ "$settings" ||
  { echo "mvn stub: the settings have no token" >&2; exit 3; }
case "${expr:-}" in
  project.version) printf 1.0-SNAPSHOT ;;
  project.groupId) printf com.deployza.family ;;
  project.artifactId) printf deployza-family-auth ;;
  project.packaging) printf war ;;
  "") echo "mvn $*" >>"$CALLS" ;;
  *) echo "mvn stub: $expr" >&2; exit 2 ;;
esac
EOF
chmod +x "$T/bin/"*
git -c init.defaultBranch=main init -q --bare "$T/origin.git"

failures=0
check() { # <what> <command>...: the command must succeed
  local what="$1"
  shift
  if "$@"; then echo "ok: $what"; else echo "FAIL: $what" >&2; failures=$((failures + 1)); fi
}
# workspace: a fresh checkout in $T/ws with build-apps cloned beside it, as Cloud Build has
# it; publish-version.sh logs its arguments and exits FAKE_PV_RC.
workspace() {
  rm -rf "$T/ws"
  git clone -q "$T/origin.git" "$T/ws" 2>/dev/null
  git -C "$T/ws" commit -q --allow-empty -m build
  mkdir "$T/ws/build-apps"
  cp "$REPO_DIR/build-maven.sh" "$REPO_DIR/maven-settings.xml" "$T/ws/build-apps/"
  printf '#!/bin/bash\necho "publish-version $*" >>"$CALLS"\nexit "${FAKE_PV_RC:-0}"\n' \
    >"$T/ws/build-apps/publish-version.sh"
}
# run <exit status wanted> <build-maven.sh's arguments>...: from a fresh workspace.
run() {
  local want="$1" rc=0
  shift
  workspace
  : >"$CALLS"
  (cd "$T/ws" && BUILD_MAVEN_WORKSPACE="$T/ws" bash build-apps/build-maven.sh "$@") \
    >"$T/out" 2>&1 || rc=$?
  cat "$T/out" >>"$T/all-out"
  [ "$rc" = "$want" ] || { echo "exit $rc, not $want:" >&2; cat "$T/out" >&2; return 1; }
}
calls() { [ "$(cut -d' ' -f1 "$CALLS" | tr '\n' ' ')" = "$1" ]; }
tagged() { git --git-dir="$T/origin.git" rev-parse -q --verify refs/tags/1.0-SNAPSHOT >/dev/null; }
not_tagged() { ! tagged; }
untag() { git --git-dir="$T/origin.git" tag -d 1.0-SNAPSHOT >/dev/null 2>&1 || true; }

check "a library builds without --app" run 0
check "  deploying, and publishing no version" calls "mvn "
check "  and is tagged" tagged
check "  with the token in its settings" grep -q fake-access-token "$T/ws/.m2/settings.xml"
untag

check "an app builds with --app" run 0 --app family-auth
check "  publishing its version first, then deploying" calls "publish-version mvn "
check "  with its coordinates" \
  grep -qx "publish-version family-auth com.deployza.family:deployza-family-auth:1.0-SNAPSHOT:war" "$CALLS"
check "  and is tagged" tagged
untag

export FAKE_PV_RC=1
check "an app whose version fails stops" run 1 --app family-auth
unset FAKE_PV_RC
check "  before mvn deploy" calls "publish-version "
check "  and isn't tagged" not_tagged

check "--app with no name fails" run 1 --app
check "another argument fails" run 1 --application family-auth
check "  before anything runs" calls ""
check "no secret is printed" sh -c '! grep -qE "fake-access-token|fake-pat" "$1"' - "$T/all-out"

[ "$failures" = 0 ] || { echo "build-maven-test: $failures failed" >&2; exit 1; }
