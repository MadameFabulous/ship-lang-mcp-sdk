#!/usr/bin/env bash
# Test the dependency graph with a cheap compiler that records its inputs.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp Makefile "$tmp"
cd "$tmp"
mkdir -p scripts tests/transport/server .build/{release,compact}
touch workspace.sexp tests/transport/server/main.sexp
cat >scripts/release.sh <<'EOF'
#!/usr/bin/env bash
set -eu
mkdir -p "$(dirname "$3")"
echo "$3" >> compiled
echo "${GC_FLOOR_KIB-compact}" > "$3"
EOF
chmod +x scripts/release.sh
# Override only bootstrap prerequisites so this test has no network dependencies.
build() { make -s -j3 SHIP= SHIP_STAMP= MUSL_STAMP= RELEASE_DEPS=scripts/release.sh "$@"; }
bins=(.build/release/greeter .build/release/mcp-client .build/release/transport-server)
touch "${bins[@]}" .build/compact/musl-copyright
goals=(release .build/release/transport-server)
check_build() {
  local floor=$1 count=$2
  shift 2
  : > compiled
  build "${goals[@]}" "$@"
  [[ $(wc -l <compiled) == "$count" ]]
  for bin in "${bins[@]}"; do [[ $(<"$bin") == "$floor" ]]; done
}
unset RELEASE_GC_FLOOR_KIB GC_FLOOR_KIB
check_build 512 3
check_build 512 0 RELEASE_GC_FLOOR_KIB=512
GC_FLOOR_KIB=2048 check_build 512 0
build -n "${goals[@]}" RELEASE_GC_FLOOR_KIB=4096 > dry-run
[[ $(grep -c 'GC_FLOOR_KIB=4096 scripts/release.sh' dry-run) == 3 ]]
check_build 4096 3 RELEASE_GC_FLOOR_KIB=4096
check_build 4096 0 RELEASE_GC_FLOOR_KIB=4096
for bad in '' 63 0 -64 0512 64.5 10000000000 '512 ' '512KiB' '64;touch unexpected' \
           "\$(shell touch unexpected)" "64'foo" $'64\n128'; do
  if build "${goals[@]}" "RELEASE_GC_FLOOR_KIB=$bad" >err 2>&1; then exit 1; fi
  grep -q 'RELEASE_GC_FLOOR_KIB must be an integer >= 64' err
  [[ ! -e unexpected && ! -s compiled ]]
done
check_build 4096 0 RELEASE_GC_FLOOR_KIB=4096
check_build 512 3
build .build/release/transport-server RELEASE_GC_FLOOR_KIB=64
[[ $(<.build/release/transport-server) == 64 && $(<.build/release/greeter) == 512 ]]
check_build 64 2 RELEASE_GC_FLOOR_KIB=64
compact_bins=(.build/compact/greeter .build/compact/mcp-client)
build compact RELEASE_GC_FLOOR_KIB=invalid
for bin in "${compact_bins[@]}"; do [[ $(<"$bin") == compact ]]; done
rm -f "${compact_bins[@]}"
check_build 512 5 compact
for bin in "${compact_bins[@]}"; do [[ $(<"$bin") == compact ]]; done
check_build 512 0 compact
for bin in "${compact_bins[@]}"; do [[ $(<"$bin") == compact ]]; done
echo "GC floor transitions, parallel builds and invalid inputs passed"
