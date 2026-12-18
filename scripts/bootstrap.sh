#!/usr/bin/env bash
# Stage a verified input next to its destination. Only the completed tree
# gets a stamp. An explicit archive belongs to the caller and is read-only.
set -euo pipefail
die() { echo "$*" >&2; exit 1; }
case $1 in
  ship)
    expected=$SHIP_SHA
    cache=.build/ship-$expected.tar.gz
    archive=${SHIP_ARCHIVE-$cache}
    url=$SHIP_URL
    ;;
  musl)
    [[ $(uname -sm) == "Linux x86_64" ]] || die "The compact profile requires x86-64 Linux."
    command -v dpkg-deb >/dev/null || die "Install dpkg-deb to unpack the compact musl sysroot."
    expected=$MUSL_SHA
    cache=.build/musl/$MUSL_DEB
    archive=${MUSL_ARCHIVE-$cache}
    url=$MUSL_URL
    ;;
  *) die "Unknown dependency: $1" ;;
esac

dest=.build/$1
stamp=.verified-$expected
hint="Set ${1^^}_ARCHIVE to a saved file or ${1^^}_URL to a source matching SHA-256 $expected."
mkdir -p .build
exec 9>"$dest.lock"
flock 9

work=$(mktemp -d "$dest.tmp.XXXXXXXX")
cleanup() {
  if [[ ( -e $work/previous || -L $work/previous ) && ! -e $dest && ! -L $dest ]]; then
    mv -T "$work/previous" "$dest" || return 1
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
digest() { sha256sum < "$1" | cut -d " " -f1; }

archive_var=${1^^}_ARCHIVE
if [[ -v $archive_var || -f $cache ]]; then
  [[ -f $archive && -r $archive ]] || die "Cannot read $1 archive '$archive'. $hint"
  # Unpack the same bytes we verified even if the source changes externally.
  cp -- "$archive" "$work/input"
  archive=$work/input
  actual=$(digest "$archive")
fi
if [[ ! -v $archive_var && ${actual:-} != "$expected" ]]; then
  archive=$work/download
  curl -fsSL --retry 2 --connect-timeout 30 -o "$archive" -- "$url" ||
    die "Cannot download $1. $hint"
  actual=$(digest "$archive")
fi
[[ $actual == "$expected" ]] || die "$1 checksum mismatch (got $actual). $hint"
# Another make may have finished while we waited for the lock.
[[ ! -f $dest/$stamp ]] || exit 0

tree=$work/tree
mkdir "$tree"
if [[ $1 == ship ]]; then
  tar -xzf "$archive" -C "$tree"
  [[ -f $tree/Makefile && -f $tree/bootstrap/Makefile && -d $tree/bootstrap/vendor &&
     -d $tree/libs/mcp && -d $tree/libs/json_schema ]] || die "Incomplete Ship source archive."
  if [[ $archive == "$work/download" ]]; then mv -fT "$archive" "$cache"; fi
else
  dpkg-deb -x "$archive" "$tree"
  [[ -f $tree/usr/lib/x86_64-linux-musl/libc.a && -f $tree/usr/share/doc/musl-dev/copyright ]] ||
    die "Incomplete musl sysroot or missing copyright notice."
  # Preserve the package path used by earlier checkouts for offline rebuilds.
  mv -T "$archive" "$tree/$MUSL_DEB"
fi
touch "$tree/$stamp"
if [[ -e $dest || -L $dest ]]; then
  # GNU coreutils 9.5+ can atomically exchange two populated directories.
  if mv --exchange --no-copy -T "$tree" "$dest" 2>/dev/null; then exit 0; fi
  mv -T "$dest" "$work/previous"
fi
mv -T "$tree" "$dest"
