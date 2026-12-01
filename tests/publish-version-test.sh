#!/bin/bash
# publish-version.sh, offline, run by check.sh. gcloud, curl and timeout are stubs, and the
# release bucket a folder the curl stub serves as GCS's JSON API: it lists, reads, and creates
# an object only with ifGenerationMatch=0, answering 412 when it exists. It writes only under
# its own temporary folder, removed on exit.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/publish-version-test.XXXXXX")"
trap 'rm -rf "$T" || echo "publish-version-test: could not remove $T" >&2' EXIT
mkdir -p "$T/bin" "$T/gcs" "$T/home" "$T/app/deploy/templates"
SCRIPT="$REPO_DIR/publish-version.sh"
export PATH="$T/bin:$PATH" FAKE_GCS="$T/gcs" CALLS="$T/calls" HOME="$T/home"

cat >"$T/bin/timeout" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
cat >"$T/bin/gcloud" <<'EOF'
#!/bin/bash
[ "$1 $2" = "auth print-access-token" ] || { echo "gcloud stub: $*" >&2; exit 2; }
echo fake-access-token
EOF
# curl: GCS's JSON API on dz-builds-releases, kept as FAKE_GCS/<object>. Each call goes to CALLS.
cat >"$T/bin/curl" <<'EOF'
#!/bin/bash
grep -q 'Authorization: Bearer fake-access-token' || { echo "curl stub: no token" >&2; exit 3; }
method=GET out="" data="" prefix="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2" ;;
    -X) method="$2" ;;
    --data-binary) data="${2#@}" ;;
    --data-urlencode) case "$2" in prefix=*) prefix="${2#prefix=}" ;; esac ;;
    https://*) url="$1" ;;
  esac
  shift
done
B=https://storage.googleapis.com
if [ -n "${FAKE_STATUS:-}" ]; then echo "fail $method" >>"$CALLS"; printf '%s' "$FAKE_STATUS"; exit 0; fi
case "$method $url" in
  "GET $B/storage/v1/b/dz-builds-releases/o")
    echo "list $prefix" >>"$CALLS"
    { printf '{\n "items": [\n'
      if [ -z "${FAKE_HIDE_LIST:-}" ] && [ -d "$FAKE_GCS/$prefix" ]; then
        (cd "$FAKE_GCS" && find "$prefix" -type f | sort) | sed 's/.*/  {"name": "&"},/'
      fi
      printf ' ]\n}\n'; } >"$out"
    printf 200 ;;
  "GET $B/storage/v1/b/dz-builds-releases/o/"*"?alt=media")
    name="${url#$B/storage/v1/b/dz-builds-releases/o/}"; name="${name%\?alt=media}"; name="${name//%2F//}"
    echo "get $name" >>"$CALLS"
    if [ -f "$FAKE_GCS/$name" ]; then cp "$FAKE_GCS/$name" "$out" && printf 200; else printf 404; fi ;;
  "POST $B/upload/storage/v1/b/dz-builds-releases/o?uploadType=media&ifGenerationMatch=0&name="*)
    name="${url##*&name=}"; name="${name//%2F//}"
    echo "put $name" >>"$CALLS"
    if [ -e "$FAKE_GCS/$name" ]; then printf 412
    else mkdir -p "$(dirname "$FAKE_GCS/$name")" && cp "$data" "$FAKE_GCS/$name" && printf 200; fi ;;
  *) echo "refused $method $url" >>"$CALLS"; echo "curl stub: refused $method $url" >&2; exit 3 ;;
esac
EOF
chmod +x "$T/bin/"*
cd "$T/app"

failures=0
check() { # <what> <command>...: the command must succeed
  local what="$1"
  shift
  if "$@"; then echo "ok: $what"; else echo "FAIL: $what" >&2; failures=$((failures + 1)); fi
}
# run <exit status wanted> <publish-version.sh's arguments>...: its output in $T/out.
run() {
  local want="$1" rc=0
  shift
  : >"$CALLS"
  bash "$SCRIPT" "$@" >"$T/out" 2>&1 || rc=$?
  cat "$T/out" >>"$T/all-out"
  [ "$rc" = "$want" ] || { echo "exit $rc, not $want:" >&2; cat "$T/out" >&2; return 1; }
}
puts() { [ "$(grep -c '^put ' "$CALLS" || true)" = "$1" ]; }
only_reads() { ! grep -qvE '^(list|get) ' "$CALLS"; }
nothing_called() { [ ! -s "$CALLS" ]; }
templates() { # <install.properties' text>: deploy/templates/, two files
  rm -rf deploy/templates && mkdir -p deploy/templates
  printf '%s\n' "$1" >deploy/templates/install.properties
  printf 'db.url=__DB_URL__\n' >deploy/templates/tier.properties
}
V="$T/gcs/versions/family-auth"
C=com.deployza.family:deployza-family-auth

templates 'install.port=__PORT__'
check "a new snapshot is published" run 0 family-auth "$C:1.0-SNAPSHOT:war"
check "  with its version.properties" \
  test "$(cat "$V/1.0-SNAPSHOT/version.properties")" = "artifact=$C:1.0-SNAPSHOT:war"
check "  and its templates, as they are" diff -r deploy/templates "$V/1.0-SNAPSHOT/templates"
check "  version.properties last" test "$(tail -n1 "$CALLS")" = "put versions/family-auth/1.0-SNAPSHOT/version.properties"
check "a re-run with the same files passes" run 0 family-auth "$C:1.0-SNAPSHOT:war"
check "  and writes nothing" only_reads

templates 'install.port=__PORT__
install.heap=__HEAP__'
check "a snapshot with another template fails" run 1 family-auth "$C:1.0-SNAPSHOT:war"
check "  naming the version to bump" grep -q "bump the version past 1.0-SNAPSHOT" "$T/out"
check "  and writes nothing" only_reads
check "  and the folder stays" grep -qx 'install.port=__PORT__' "$V/1.0-SNAPSHOT/templates/install.properties"

check "a new release is published" run 0 family-auth "$C:1.0.0:war"
check "  every file" puts 3
printf 'KEY=__KEY__\n' >deploy/templates/.env
check "a .env template is published" run 0 family-auth "$C:1.1.0:war"
check "  as it is" cmp -s deploy/templates/.env "$V/1.1.0/templates/.env"
check "  and a re-run passes" run 0 family-auth "$C:1.1.0:war"
check "  writing nothing" only_reads
rm deploy/templates/.env
check "other coordinates for the same version fail" run 1 family-auth "$C:1.0.0:jar"
check "  naming version.properties" grep -q "(version.properties)" "$T/out"
printf 'x=__X__\n' >deploy/templates/extra.properties
check "a template added fails" run 1 family-auth "$C:1.0.0:war"
check "  naming it" grep -q "(templates/extra.properties)" "$T/out"
rm deploy/templates/extra.properties deploy/templates/tier.properties
check "a template removed fails" run 1 family-auth "$C:1.0.0:war"
check "  naming it" grep -q "(templates/tier.properties)" "$T/out"
check "  and writes nothing" only_reads

templates 'install.port=__PORT__'
mkdir -p "$V/2.0.0/templates" && cp deploy/templates/install.properties "$V/2.0.0/templates/"
check "a folder part-written is finished" run 0 family-auth "$C:2.0.0:war"
check "  writing only what it lacks" puts 2
check "  and no file twice" sh -c '! grep -q "put .*install.properties" "$1"' - "$CALLS"
mkdir -p "$V/2.1.0/templates" && printf 'other\n' >"$V/2.1.0/templates/install.properties"
check "a folder part-written with other files fails" run 1 family-auth "$C:2.1.0:war"
check "  and writes nothing" only_reads

export FAKE_HIDE_LIST=1
check "a folder written since the listing, the same, passes" run 0 family-auth "$C:1.0-SNAPSHOT:war"
check "  each create refused, then compared" grep -q "version.properties is already there" "$T/out"
templates 'install.port=__OTHER__'
check "one written since, with other files, fails" run 1 family-auth "$C:1.0-SNAPSHOT:war"
unset FAKE_HIDE_LIST
check "  and the folder stays" grep -qx 'install.port=__PORT__' "$V/1.0-SNAPSHOT/templates/install.properties"

templates 'install.port=__PORT__'
export FAKE_STATUS=500
check "a bucket error fails" run 1 family-auth "$C:3.0.0:war"
unset FAKE_STATUS
check "  and writes nothing" test ! -e "$V/3.0.0"
check "a bad version fails" run 1 family-auth "$C:1.0-beta:war"
check "bad coordinates fail" run 1 family-auth "$C"
check "a bad app name fails" run 1 ../family-auth "$C:3.0.0:war"
check "  before it calls the bucket" nothing_called
mkdir deploy/templates/sub
check "a subfolder in the templates fails" run 1 family-auth "$C:3.0.0:war"
rmdir deploy/templates/sub
ln -s install.properties deploy/templates/link.properties
check "a link in the templates fails" run 1 family-auth "$C:3.0.0:war"
rm deploy/templates/link.properties
rm -r deploy/templates
check "no templates folder fails" run 1 family-auth "$C:3.0.0:war"
check "  before it calls the bucket" nothing_called
check "  and nothing was written" test ! -e "$V/3.0.0"
check "no secret is printed" sh -c '! grep -q fake-access-token "$1"' - "$T/all-out"

[ "$failures" = 0 ] || { echo "publish-version-test: $failures failed" >&2; exit 1; }
