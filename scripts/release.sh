#!/usr/bin/env bash
# Build one Linux executable with the pinned Ship POSIX runtime. Keep the whole
# LLVM module together so the optimizer can inline across Ship's normal shards.
set -euo pipefail

die() { echo "$*" >&2; exit 1; }

require_executable() {
  local path
  path=$(type -P -- "$2" || true)
  [[ -f $path && -x $path ]] || die "Missing $1 executable: $2"
}

gcc_startup() {
  local path
  # GCC prints the input name and succeeds when the requested file is absent.
  path=$(gcc -print-file-name="$1") || die "Cannot locate GCC startup file $1"
  [[ $path == */* && -f $path ]] || die "Missing GCC startup file $1 (got '$path')"
  printf '%s\n' "$path"
}

[[ $# -ge 3 && $# -le 4 && -n $1 && -n $2 && -n $3 ]] ||
  die "Usage: $0 <program> <sources-dir> <output> [release|compact]"
program=$1
sources=$2
output=$3
profile=${4-release}
[[ ! -d $output ]] || die "Output path is a directory: $output"
[[ $profile == release || $profile == compact ]] ||
  die "Unsupported profile '$profile'. Expected 'release' or 'compact'."

if [[ $profile == release ]]; then
  gc_floor_kib=${GC_FLOOR_KIB-512}
  if [[ ! $gc_floor_kib =~ ^[1-9][0-9]*$ ]] || (( ${#gc_floor_kib} > 10 || gc_floor_kib < 64 )); then
    die "GC_FLOOR_KIB must be an integer >= 64 (got: $gc_floor_kib)."
  fi
  gc_floor_words=$(( gc_floor_kib * 128 ))
fi

[[ $(uname -s) == Linux ]] || die "The $profile profile requires Linux ELF."
arch=$(uname -m)
if [[ $profile == compact ]]; then
  [[ $arch == x86_64 ]] || die "The compact profile requires x86-64 Linux for the pinned musl sysroot."
else
  [[ $arch == x86_64 || $arch == aarch64 ]] || die "The release profile requires Linux x86_64 or aarch64."
fi

shipc=${SHIPC:-.build/local/usr/local/bin/shipc}
clang=${CLANG:-clang-19}
require_executable SHIPC "$shipc"
require_executable CLANG "$clang"
for tool in awk sed; do require_executable "$tool" "$tool"; done

libraries=()
add_library() {
  local file start=${#libraries[@]}
  for file in "$2"/*.sexp; do
    [[ -f $file ]] || continue
    [[ $1 == McpSdk && $file == *-tests.sexp ]] && continue
    libraries+=(--library "$1" "$file")
  done
  (( ${#libraries[@]} > start )) || die "Missing $1 library sources in $2"
}
add_library JsonSchema .build/ship/libs/json_schema
add_library Mcp .build/ship/libs/mcp
add_library McpSdk libs/mcp_sdk
program_sources=("$sources"/*.sexp)
[[ -f ${program_sources[0]} ]] || die "Missing program sources in $sources"

vendor=.build/ship/bootstrap/vendor
for file in "$vendor"/runtime_common/ship_rt.h "$vendor"/runtime_posix/{rt_os_posix.c,rt_fiber_ctx.S,rt_posix_{core,files,net,async}.inc}; do
  [[ -f $file ]] || die "Missing Ship runtime input: $file"
done

if [[ $profile == compact ]]; then
  require_executable gcc gcc
  musl_include=.build/musl/usr/include/x86_64-linux-musl
  lib=.build/musl/usr/lib/x86_64-linux-musl
  for file in "$musl_include/stdlib.h" "$lib"/{rcrt1.o,crti.o,crtn.o,libc.a}; do
    [[ -f $file ]] || die "Missing compact musl sysroot file: $file"
  done
  crtbeginS=$(gcc_startup crtbeginS.o)
  crtendS=$(gcc_startup crtendS.o)
  clang_resource_dir=$("$clang" -print-resource-dir) || die "Cannot locate Clang resource headers with $clang"
  [[ -n $clang_resource_dir && -d $clang_resource_dir/include ]] || die "Missing Clang resource headers in $clang_resource_dir/include"
fi

mkdir -p "$(dirname "$output")"
scratch=$(mktemp -d "${output}.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

# Ship emits a private constant per use. Only the contents of static method
# tables and string/byte literals matter. Let LLVM pool identical copies so
# the loader relocates each shared table just once. Classify functions in two
# passes so generated lambdas and callbacks inherit their enclosing function's
# tier. These are heuristics for the MCP server and client hot paths. Code outside the
# main request path gets optsize, with cold reserved for less frequent calls.
"$shipc" --target llvm --program "$program" \
  "${libraries[@]}" "${program_sources[@]}" | sed -E \
  -e 's/^(@dictionary\.[0-9]+ = private )constant (\[[0-9]+ x ptr\]) /\1unnamed_addr constant \2 /' \
  -e 's/^(@str\.[A-Za-z0-9_.]+ = private )constant (\{ i64, \[[0-9]+ x i8\] \}) /\1unnamed_addr constant \2 /' \
  > "$scratch/raw.ll"

awk '
  # -1 = cold, 0 = neutral, positive = hot. Distinguish the collector (2)
  # and SDK/stdlib (3) so the build fails if either group has no matches.
  function classify(line) {
    if (line ~ / alwaysinline /) return 1
    if (line ~ /@(result\.)?ship_f[0-9]+\.(McpSdk\.(HttpHeaders\.(validate_checked|walk_schema)|HttpServer\.(endpoint|listen)|server)|Std\.Map\.Buf\.(remove|delete|rebalance))[.(]/) {
      return -1
    }
    if (line ~ /@(ship_heap_|rt\.collect\.|rt\.grow|rt\.allocate\.slow|rt\.reclaim|rt\.resources\.sweep|rt\.fiber\.roots|rt\.page\.)/) {
      return 2
    }
    if (line !~ / cold / && (line ~ /@(rt_view_is_utf8|rt\.utf8\.|rt_alloc|rt\.copy|rt_packed_|rt_eq|rt_append|rt_truncate|rt_buf_|rt_lock_|rt_unlock|rt_take|rt_bytes_|rt_push_byte|rt\.array\.|order\.rt\.|rt\.order\.|rt_net_try_read_into|rt_net_try_write|rt_net_read_into|rt_net_write_all|rt_net_monotonic_ms|rt\.tcp\.lookup|rt\.tcp\.fd|rt_reactor_|rt\.reactor\.|rt\.os\.reactor\.|rt_stdin_read_into|rt_write_bytes|rt\.write\.handle|rt\.fd\.read|rt_process_try_read_out|rt_process_try_write_in|rt_copy_text|rt_join|rt_console_|rt\.console\.|rt_clock_|rt\.clock\.)/ || line ~ /@(result\.)?support\.(reactor_|watch_|timer_|view|text_view|decode_utf8|raw_trim|trim|search_|ascii_|append_view|boundary)/)) {
      return 1
    }
    if (line ~ /@(result\.)?ship_f[0-9]+\.(Std\.(Json|JsonRpc|Map|HashMap|Option|Wire\.(Value|Shape|NumberScan)|Equality|Order|Reactor|Bytes|String|Array|Process|Time\.(Clock|Mark|Instant\.unix_seconds|Duration\.(millis|to_millis|is_zero|is_negative))|Url\.Web\.(host|scheme|effective_port|request_target|authority)|Http\.(Http1|Client|Method|Header|Response|Request|Reply|open|Server\.(build_request|deadline_after)))|Mcp\.ToolResult|McpSdk\.(Stdio|Server|Tools|Response|Protocol|Client|ClientPipe|ClientResult|ClientStream|HttpServer|HttpListener|HttpClient|HttpHeaders|HttpMetadata|Sse|Tasks\.enabled|dispatch[a-z_]*|call_[a-z_]*|invoke[a-z_]*|run_plain_tool|output_[a-z_]*|write_[a-z_]*|plain_output|rich_output|block_output|prepare_inputs|tool_page[a-z_]*|build_tool_page|list_result|discovery_[a-z_]*|encode_discovery|method|admit|cached)|show_result|show_value|flush_output|greet)[.(]/) {
      return 3
    }
    if (line ~ /@(rt\.x509\.|rt_x509_|rt\.fs\.|rt_files_|rt\.unix\.|rt_unix_|rt\.float\.|rt_float_|rt\.defect\.|rt\.cgroup\.|rt\.proc\.)/ ||
        line ~ /@(result\.)?support\.(crypto_|x509_|ec_|ecdsa_|ed_|ed25519_|rsa_|mont_|bn_|der_|pack_|unpack_|terminal_|wgsl_|unicode_|directory_|decode_directory|from_hex|hex_|push_.*hex|quote_|pad_|align_|days_from_civil|mostly_binary)/ ||
        line ~ /@(result\.)?ship_f[0-9]+\.(JsonSchema\.|Std\.(Tls|X509|Crypto|Compress|Files|Sexp|Syntax|Meta|OAuth|Float|Inspect|Display|Derive|Format|Url|Uri|Time\.(Civil|Instant|Math|Duration|Offset)|Wire\.(Derive|Base64|Path|Trail|DecodeError|EncodeError)|Http\.(Server|Bind|ChunkStream|ClientError|SendOptions|StreamResponse)|Char|Io\.Transform)|Mcp\.(CoreTests|SchemaTests|Http|Stdio)|McpSdk\.(OAuth|Auth|Sampling|Elicitation|Task|Prompt|Completions|Subscriptions|Resource|Roots|Logging|Progress|ClientTasks|ClientEvents|Changes|Input|BlockTools|HttpListen|Pagination|Metadata|read_resource|supports_changes)|Access\.|Answers\.|TaskCommand\.|Reporting\.|Conformance|Diagnostics\.|Catalog\.|usage|parse_target|fail)/ ||
        line ~ /@main\(/) {
      return -1
    }
    return 0
  }
  NR == FNR {
    # Refuse new exception-handling IR before asserting nounwind below.
    if (/^[[:space:]]*(define |declare |attributes )/ && /(@_Unwind_| personality | uwtable[ (])/) exit 1
    if (/^[[:space:]]+((%[^ ]+ = )?(invoke|landingpad|catchpad|cleanuppad|catchswitch)|resume) /) exit 1
    if (/^define / && match($0, /@(result\.)?ship_f[0-9]+\./)) {
      id = substr($0, RSTART, RLENGTH)
      sub(/^@(result\.)?ship_f/, "", id)
      sub(/\.$/, "", id)
      cls = classify($0)
      fn_cls[id] = (cls > 0 ? 1 : cls)
    }
    next
  }
  /^define / {
    total++
    cls = 0
    if (match($0, /@ship\.(lambda|callback)\.[0-9]+\.[0-9]+\./)) {
      id = substr($0, RSTART, RLENGTH)
      sub(/^@ship\.(lambda|callback)\.[0-9]+\./, "", id)
      sub(/\.$/, "", id)
      if (id in fn_cls) cls = fn_cls[id]
      else cls = classify($0)
    } else {
      cls = classify($0)
    }
    if (cls == 2) hot_gc++
    if (cls == 3) hot_sdk++
    if ($0 ~ /^define internal / && (cls == -1 || $0 ~ /@(evidence|eq)\./)) {
      if (!sub(/\) /, ") unnamed_addr ")) exit 1
    }
    if (cls > 0) {
      if ($0 !~ / (alwaysinline|noinline|cold|inlinehint) / && $0 !~ /@rt_push\(/) {
        if (!sub(/ \{$/, " inlinehint {")) exit 1
      }
    } else if (cls == -1) {
      attrs = ""
      if ($0 !~ / cold /) attrs = attrs " cold"
      if ($0 !~ / optsize /) attrs = attrs " optsize"
      if (attrs != "") {
        if (!sub(/ \{$/, attrs " {")) exit 1
        cold_opt++
      }
    } else {
      if ($0 !~ / optsize /) {
        if (!sub(/ \{$/, " optsize {")) exit 1
        cold_opt++
      }
    }
  }
  { print }
  END { if (total == 0 || cold_opt == 0 || hot_sdk == 0 || hot_gc == 0) exit 1 }
' "$scratch/raw.ll" "$scratch/raw.ll" > "$scratch/program.ll" || {
  echo "Unexpected Ship LLVM IR or unwind requirements. Check the pinned compiler before optimizing." >&2
  exit 1
}
# Keep the O3 passes with selective inlinehint/optsize/cold tiers above
# (threshold 150 for hot callees, 60 for cold/neutral code), share the array
# append helper, collapse duplicate generated functions, and omit unused DWARF
# unwind tables (Ship uses shadow stacks, _setjmp/_longjmp traps, and direct
# fiber context switches without C++ or forced pthread unwinding).
flags=(-O3 -mllvm -inline-threshold=60 -mllvm -inlinehint-threshold=150
       -mllvm -force-attribute=rt_push:noinline
       -mllvm -force-attribute=nounwind
       -fno-asynchronous-unwind-tables -fno-unwind-tables
       -Xclang -fmerge-functions
       -Wno-override-module -ffunction-sections -fdata-sections)
runtime=(-I"$vendor/runtime_common" "$vendor/runtime_posix/rt_os_posix.c" "$vendor/runtime_posix/rt_fiber_ctx.S")
link=(-Wl,--gc-sections,-s,--no-eh-frame-hdr,--no-ld-generated-unwind-info -o "$scratch/bin")
if [[ $profile == compact ]]; then
  # The pinned runtime measures the GC budget in 64-bit words. Trigger at
  # max(160 KiB, live bytes) instead of max(4 MiB, 2 * live bytes). This is
  # an allocation interval, never a cap on payloads, roots or live memory.
  # Fail on compiler drift rather than silently producing the wrong profile.
  awk '
    $0 == "@rt.minimum = private constant i64 524288" {
      $0 = "@rt.minimum = private constant i64 20480"
      floor_count++
    }
    $0 == "  %growth = shl i64 %live, 1" {
      $0 = "  %growth = shl i64 %live, 0"
      growth_count++
    }
    { print }
    END { if (floor_count != 1 || growth_count != 1) exit 1 }
  ' "$scratch/program.ll" > "$scratch/compact.ll" || {
    echo "Unexpected Ship runtime. Check the pinned compiler and GC budget." >&2
    exit 1
  }
  "$clang" "${flags[@]}" -fPIE -c "$scratch/compact.ll" -o "$scratch/program.o"
  "$clang" "${flags[@]}" -fPIE -nostdinc -isystem "$clang_resource_dir/include" \
    -isystem "$musl_include" -nostdlib -static-pie \
    "$lib/rcrt1.o" "$lib/crti.o" "$crtbeginS" \
    "$scratch/program.o" "${runtime[@]}" "$lib/libc.a" -lgcc \
    "$crtendS" "$lib/crtn.o" "${link[@]}"
else
  ir="$scratch/program.ll"
  if (( gc_floor_words != 524288 )); then
    # The pinned runtime measures the GC budget in 64-bit words. Lower only
    # the allocation floor while keeping the 2x live-set growth factor intact.
    # Fail on compiler drift rather than silently keeping the upstream 4 MiB floor.
    awk -v floor="$gc_floor_words" '
      $0 == "@rt.minimum = private constant i64 524288" {
        $0 = "@rt.minimum = private constant i64 " floor
        floor_count++
      }
      { print }
      END { if (floor_count != 1) exit 1 }
    ' "$scratch/program.ll" > "$scratch/release.ll" || {
      echo "Unexpected Ship runtime. Check the pinned compiler and GC floor." >&2
      exit 1
    }
    ir="$scratch/release.ll"
  fi
  "$clang" "${flags[@]}" "$ir" "${runtime[@]}" \
    -Wl,--as-needed -lm -lpthread -ldl "${link[@]}"
fi
mv "$scratch/bin" "$output"
