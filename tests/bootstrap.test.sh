#!/usr/bin/env bash
# Exercise the Make rules offline, using tiny archives and a fake download.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
pid=
cleanup() {
  if [[ -n ${pid:-} ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$tmp"/{scripts,bin}
cp Makefile "$tmp"
cp scripts/bootstrap.sh "$tmp/scripts/"
cd "$tmp"
unset SHIP_ARCHIVE SHIP_URL MUSL_ARCHIVE MUSL_URL
cat >bin/curl <<'EOF'
#!/bin/bash
set -eu
echo "$*" >>downloads
if [[ -n ${CURL_DELAY:-} ]]; then sleep "$CURL_DELAY"; fi
while [[ $1 != -o ]]; do shift; done
cp "$4" "$2"
exit "${CURL_STATUS:-0}"
EOF
chmod +x bin/curl
export PATH="$tmp/bin:$PATH"
pin() {
  local sum
  sum=$(sha256sum <"$2")
  sed -i "s/^override ${1}_SHA := .*/override ${1}_SHA := ${sum%% *}/" Makefile
}
reject() {
  if make -s "$@" >log 2>&1; then
    echo "Expected make $* to fail" >&2
    exit 1
  fi
  if compgen -G '.build/*.tmp.*' >/dev/null; then echo 'Leaked temporary input' >&2; exit 1; fi
}

mkdir -p ship/{bootstrap/vendor,libs/mcp,libs/json_schema} .build/ship
touch ship/{Makefile,bootstrap/Makefile} .build/ship/stale
tar -czf 'saved ship.tar.gz' -C ship .
printf 'rotated' > bad
pin SHIP 'saved ship.tar.gz'
reject deps SHIP_URL=bad
grep -q SHIP_ARCHIVE log
CURL_STATUS=18 reject deps 'SHIP_URL=saved ship.tar.gz'
reject deps SHIP_ARCHIVE=bad
reject deps SHIP_ARCHIVE=missing
pin SHIP bad
reject deps SHIP_ARCHIVE=bad
[[ -f .build/ship/stale ]]
if compgen -G '.build/ship/.verified-*' >/dev/null; then exit 1; fi
pin SHIP 'saved ship.tar.gz'
: >downloads
CURL_DELAY=0.2 make -s deps 'SHIP_URL=saved ship.tar.gz' &
pid=$!
CURL_DELAY=0.2 make -s deps 'SHIP_URL=saved ship.tar.gz'
wait "$pid"
pid=
[[ $(wc -l <downloads) == 1 && ! -e .build/ship/stale ]]
[[ -f .build/ship/bootstrap/Makefile && ! -e .build/musl ]]
reject deps SHIP_ARCHIVE=bad
rm -rf .build
: >downloads
make -s deps 'SHIP_ARCHIVE=saved ship.tar.gz'
make -s deps
[[ ! -s downloads && -f .build/ship/Makefile && $(<bad) == rotated ]]
echo "Ship archive checks passed"

# Build a tiny Debian package so this also exercises the real extractor.
notice=.build/compact/musl-copyright
mkdir -p pkg/{DEBIAN,usr/lib/x86_64-linux-musl,usr/share/doc/musl-dev}
chmod 755 pkg/DEBIAN
cat >pkg/DEBIAN/control <<'EOF'
Package: musl-dev
Architecture: amd64
Version: 1.0
Maintainer: Test <test@example.org>
Description: Offline bootstrap fixture
EOF
touch pkg/usr/lib/x86_64-linux-musl/libc.a
echo 'test notice' > pkg/usr/share/doc/musl-dev/copyright
dpkg-deb --root-owner-group --build pkg 'saved musl.deb' >/dev/null
pin MUSL 'saved musl.deb'
# Restrict PATH to prove platform/tool diagnostics precede any network use.
for tool in make bash grep uname; do ln -s "$(type -P "$tool")" "bin/$tool"; done
PATH="$tmp/bin" reject "$notice"
grep -q dpkg-deb log
rm bin/uname
printf '#!/bin/bash\necho Linux aarch64\n' >bin/uname
chmod +x bin/uname
reject "$notice"
grep -q x86-64 log
rm bin/uname
reject "$notice" MUSL_ARCHIVE=bad
reject "$notice" MUSL_ARCHIVE=missing
reject "$notice" MUSL_ARCHIVE=
[[ ! -s downloads ]]
reject "$notice" MUSL_URL=bad
grep -q MUSL_ARCHIVE log
pin MUSL bad
reject "$notice" MUSL_ARCHIVE=bad
[[ ! -e .build/musl && ! -e $notice ]]
pin MUSL 'saved musl.deb'
make -s "$notice" 'MUSL_URL=saved musl.deb'
cmp "$notice" pkg/usr/share/doc/musl-dev/copyright
reject "$notice" MUSL_ARCHIVE=bad
rm -rf .build
: >downloads
make -s "$notice" 'MUSL_ARCHIVE=saved musl.deb'
cmp "$notice" pkg/usr/share/doc/musl-dev/copyright
[[ ! -s downloads && ! -e .build/ship ]]
cmp 'saved musl.deb' .build/musl/*.deb
rm .build/musl/.verified-*
make -s "$notice"
[[ ! -s downloads ]]
echo "musl package and notice checks passed"
