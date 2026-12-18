#!/usr/bin/env bash
# Exercise the actual preflight and IR rewrites without building a compiler.
set -euo pipefail
build=$(cd "$(dirname "$0")/.." && pwd)/scripts/release.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

vendor=.build/ship/bootstrap/vendor
shipc=.build/local/usr/local/bin/shipc
musl=.build/musl/usr
lib=$musl/lib/x86_64-linux-musl
mkdir -p bin "${shipc%/*}" "$vendor"/runtime_{common,posix} .build/ship/libs/{json_schema,mcp} \
  libs/mcp_sdk src "$lib" "$musl/include/x86_64-linux-musl" clang/include gcc
touch "$vendor"/runtime_common/ship_rt.h "$vendor"/runtime_posix/{rt_os_posix.c,rt_fiber_ctx.S,rt_posix_{core,files,net,async}.inc} \
  .build/ship/libs/{json_schema,mcp}/lib.sexp libs/mcp_sdk/{server,server-tests}.sexp src/main.sexp \
  "$lib"/{rcrt1.o,crti.o,crtn.o,libc.a} "$musl/include/x86_64-linux-musl/stdlib.h" gcc/crt{begin,end}S.o

for tool in bash cat cp dirname mkdir mktemp mv rm sed awk; do
  ln -s "$(type -P "$tool")" "bin/$tool"
done
cat >bin/uname <<'EOF'
#!/bin/bash
case $1 in
  -s) echo "${OS:-Linux}" ;;
  -m) echo "${ARCH:-x86_64}" ;;
esac
EOF
cat >bin/gcc <<'EOF'
#!/bin/bash
echo "${CRT-gcc/${1#*=}}"
EOF
cat >"$shipc" <<'EOF'
#!/bin/bash
echo "$*" > invoked
if [[ ${UNWIND:-} ]]; then echo 'define void @bad() uwtable {'; fi
if [[ ${RT_MIN_MODE:-single} == single ]]; then
  echo '@rt.minimum = private constant i64 524288'
elif [[ ${RT_MIN_MODE:-single} == dup ]]; then
  echo '@rt.minimum = private constant i64 524288'
  echo '@rt.minimum = private constant i64 524288'
fi
cat <<'IR'
@dictionary.0 = private constant [2 x ptr] zeroinitializer
@str.hello = private constant { i64, [5 x i8] } { i64 5, [5 x i8] c"hello" }
define void @ship_heap_alloc() {
  %growth = shl i64 %live, 1
  ret void
}
define internal void @ship_f2.Std.Format.show() {
  ret void
}
define internal void @ship.callback.9.2.cb() {
  ret void
}
define void @ship_f1.McpSdk.Server.run() {
IR
if [[ ${INVOKE:-} ]]; then echo '  invoke void @callee() to label %ok unwind label %err'; fi
if [[ ${LANDINGPAD:-} ]]; then echo '  %lp = landingpad { ptr, i32 } cleanup'; fi
cat <<'IR'
  ret void
}
define internal void @ship.lambda.7.1.body() {
  ret void
}
define void @ship_f3.Custom.helper() {
  ret void
}
IR
EOF
cat >bin/clang-19 <<'EOF'
#!/bin/bash
if [[ $1 == -print-resource-dir ]]; then echo "$PWD/clang"; exit; fi
while (( $# )); do
  case $1 in
    *.ll) cp "$1" last.ll ;;
    -o) echo built > "$2" ;;
  esac
  shift
done
EOF
chmod +x "$shipc" bin/{uname,gcc,clang-19}
echo preserved > output
run() { env -i PATH="$tmp/bin" "$@"; }
reject() {
  local reason=$1
  shift
  if run "$@" 2>error || ! grep -Fq "$reason" error || [[ -e invoked || $(<output) != preserved ]]; then
    echo "Expected early failure for $* ($reason)" >&2
    cat error >&2
    exit 1
  fi
}
args=("$build" greeter src output)
reject Usage "$build" greeter src
reject Usage "${args[@]}" release extra
reject Usage "$build" '' src output
reject directory "$build" greeter src bin
for profile in debug ''; do reject 'Unsupported profile' "${args[@]}" "$profile"; done
for floor in 32 '' 0512 63 10000000000 64abc; do reject GC_FLOOR_KIB GC_FLOOR_KIB="$floor" "${args[@]}"; done
for profile in release compact; do reject 'Linux ELF' OS=Darwin "${args[@]}" "$profile"; done
reject 'x86-64 Linux' ARCH=aarch64 "${args[@]}" compact
reject 'x86_64 or aarch64' ARCH=riscv64 "${args[@]}"
reject SHIPC SHIPC=./output "${args[@]}"
reject CLANG CLANG=./missing "${args[@]}"
reject CLANG CLANG=clang-20 "${args[@]}"
reject 'program sources' "$build" greeter absent output
for file in crtbeginS.o crtendS.o; do
  touch "$file" # A local file must not mask GCC returning a bare filename.
  reject "$file" CRT="$file" "${args[@]}" compact
done
reject crtbeginS CRT=./missing "${args[@]}" compact

without() {
  local path=$1 reason=$2
  mv "$path" missing
  reject "$reason" "${args[@]}" compact
  mv missing "$path"
}
without "$shipc" SHIPC
without bin/clang-19 CLANG
without bin/gcc gcc
without .build/ship/libs/json_schema JsonSchema
without .build/ship/libs/mcp Mcp
without libs/mcp_sdk/server.sexp McpSdk
without "$musl/include" stdlib.h
without clang/include 'resource headers'
for file in "$vendor"/runtime_{common,posix}/* "$lib"/* "$musl"/include/*/stdlib.h; do
  without "$file" "${file##*/}"
done

run CLANG="$tmp/bin/clang-19" "${args[@]}" compact
grep -Fxq '@rt.minimum = private constant i64 20480' last.ll
grep -Fq '%growth = shl i64 %live, 0' last.ll
grep -Fxq '@dictionary.0 = private unnamed_addr constant [2 x ptr] zeroinitializer' last.ll
grep -Fxq '@str.hello = private unnamed_addr constant { i64, [5 x i8] } { i64 5, [5 x i8] c"hello" }' last.ll
grep -Fxq 'define void @ship_heap_alloc() inlinehint {' last.ll
grep -Fxq 'define void @ship_f1.McpSdk.Server.run() inlinehint {' last.ll
grep -Fxq 'define internal void @ship.lambda.7.1.body() inlinehint {' last.ll
grep -Fxq 'define internal void @ship_f2.Std.Format.show() unnamed_addr cold optsize {' last.ll
grep -Fxq 'define internal void @ship.callback.9.2.cb() unnamed_addr cold optsize {' last.ll
grep -Fxq 'define void @ship_f3.Custom.helper() optsize {' last.ll

for mode in missing dup; do
  echo preserved >output
  if run CLANG="$tmp/bin/clang-19" RT_MIN_MODE="$mode" "${args[@]}" compact 2>error; then exit 1; fi
  grep -Fq 'Unexpected Ship runtime' error
  [[ $(<output) == preserved ]]
done

rm bin/gcc
run "${args[@]}"
grep -Fxq '@rt.minimum = private constant i64 65536' last.ll
grep -Fq 'server.sexp' invoked
if grep -q 'server-tests.sexp' invoked; then exit 1; fi

run GC_FLOOR_KIB=768 "${args[@]}" release
grep -Fxq '@rt.minimum = private constant i64 98304' last.ll

mv "$shipc" 'bin/custom shipc'
mv bin/clang-19 bin/custom-clang
run ARCH=aarch64 SHIPC="$tmp/bin/custom shipc" CLANG=custom-clang GC_FLOOR_KIB=4096 "${args[@]}" release
grep -Fxq '@rt.minimum = private constant i64 524288' last.ll

for mode in missing dup; do
  echo preserved >output
  if run SHIPC='custom shipc' CLANG=custom-clang RT_MIN_MODE="$mode" "${args[@]}" release 2>error; then exit 1; fi
  grep -Fq 'Unexpected Ship runtime' error
  [[ $(<output) == preserved ]]
done

for bad_ir in UNWIND=1 INVOKE=1 LANDINGPAD=1; do
  echo preserved >output
  if run "$bad_ir" SHIPC='custom shipc' CLANG=custom-clang "${args[@]}" 2>error; then exit 1; fi
  grep -Fq 'Unexpected Ship LLVM IR' error
  [[ $(<output) == preserved ]]
done
echo "Optimized build preflight and IR checks passed"
