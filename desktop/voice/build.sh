#!/bin/sh
# Makes out/NAME.wasm, the engine that hears with no company, NAME being the start of its SHA-256, which
# cmd/cosmic/static/desktop/voice.js names: the source at a pinned commit, by the tree's own zig, so the same bytes each time.
# It is not in the page or in cosmic: a page loads it when a person first wants it, from https://use.cosmic.as/voice/.
set -e
COMMIT=fcdf11ce393741db1bf7a84c9d3b6d74c6684866; REPO=https://github.com/handy-computer/transcribe.cpp
here=$(cd "$(dirname "$0")" && pwd); tree=$here/../..; to=$here/out
made=$(mktemp -d); trap 'rm -rf "$made"' EXIT
git init -q "$made/from"; git -C "$made/from" fetch -q --depth 1 "$REPO" "$COMMIT"; git -C "$made/from" checkout -q FETCH_HEAD
cp "$here/voice.cpp" "$here/shim.h" "$made"; cd "$made"
src=from/src; ggml=from/ggml/src; cpu=$ggml/ggml-cpu

# There are no exceptions here: what would throw ends the engine, and the page says so.
find $src $ggml \( -name '*.cpp' -o -name '*.h' \) -exec sed -i \
  -e 's/^\( *\)try {/\1if (true) {/' -e 's/} catch (const std::[a-z_]* *& *\(e\|ex\)) {/} else if (struct { const char * what() { return ""; } } \1; false) {/' \
  -e 's/} catch (.*) {/} else if (false) {/' -e 's/throw std::[a-z_]*([^;]*);/abort();/' -e 's/^\( *\)throw;/\1abort();/' \
  -e 's/std::ifstream/InFile/g' -e 's/std::ofstream/NoFile/g' {} +
# No engine or model is looked for on a disk, and the two forms of Moonshine are the only models.
sed -i '/^static ggml_backend_reg_t ggml_backend_load_best/,/^}/c static ggml_backend_reg_t ggml_backend_load_best(const char *, bool, const char *) { return nullptr; }' $ggml/ggml-backend-reg.cpp
sed -i 's/^    return fopen(fname, mode);/    (void) mode; extern FILE * voice_model(void); return voice_model();/' $ggml/ggml.c
sed -i '/static const Arch \* const k_archs\[\] = {/,/};/c static const Arch * const k_archs[] = { \&moonshine::arch, \&moonshine_streaming::arch };' $src/transcribe-arch.cpp
sed -i 's/return std::filesystem::status(.*/(void) ec; return true;/' $src/transcribe-path.h
sed -i -e 's/!std::filesystem::is_directory(\(.*\), ec))/((void) ec, false))/' -e 's/std::filesystem::weakly_canonical(\(.*\), ec);/\1;/' $src/transcribe.cpp
major=$(sed -n 's/.*GGML_VERSION_MAJOR \([0-9]*\).*/\1/p' from/ggml/CMakeLists.txt | head -1)
printf '#pragma once\n#define GGML_VERSION "%s"\n#define GGML_COMMIT "%s"\n#define GGML_VERSION_MAJOR %s\n#define GGML_VERSION_MINOR 0\n#define GGML_VERSION_PATCH 0\n' "$major" "$COMMIT" "$major" > $ggml/ggml-version.h

export zig="$tree/bin/zig" flags="-target wasm32-wasi -O3 -DNDEBUG -msimd128 -ffunction-sections -fdata-sections -DGGML_SCHED_MAX_SPLIT_INPUTS=2 -DGGML_USE_CPU -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_MMAN -Ifrom/include -I$src -Ifrom/ggml/include -I$ggml -I$cpu"
ls voice.cpp $src/transcribe*.cpp $src/arch/moonshine/*.cpp $src/arch/moonshine_streaming/*.cpp $src/causal_lm/*.cpp $src/conformer/*.cpp \
  $ggml/gguf.cpp $ggml/ggml-backend-reg.cpp $ggml/ggml.c $ggml/ggml-alloc.c $ggml/ggml-backend.cpp $ggml/ggml-backend-meta.cpp $ggml/ggml-backend-dl.cpp $ggml/ggml-threading.cpp $ggml/ggml-quants.c \
  $cpu/*.c $cpu/*.cpp $cpu/tiled/tiled.cpp $cpu/tiled/tiled-kernel.cpp $cpu/arch/wasm/quants.c | grep -v '/\(hbm\|cpu-feats\)\.cpp' |
  xargs -P 4 -I {} sh -c 'case {} in *.cpp) how="c++ -std=c++17 -fno-exceptions -include shim.h";; *) how="cc -std=gnu11 -D_GNU_SOURCE";; esac
    "$zig" $how $flags -c {} -o "$(echo {} | tr / _).o" 2> "$(echo {} | tr / _).log" || { echo "{} does not compile" >&2; cat "$(echo {} | tr / _).log" >&2; exit 255; }'
"$zig" c++ -target wasm32-wasi -O3 -mexec-model=reactor $(ls *.o | LC_ALL=C sort) -o voice.wasm -s -Wl,--gc-sections -Wl,-z,stack-size=1048576 -lwasi-emulated-process-clocks -lwasi-emulated-signal -lwasi-emulated-mman
sum=$(sha256sum voice.wasm | cut -c1-64); rm -rf "$to"; mkdir "$to"; cp voice.wasm "$to/$(echo "$sum" | cut -c1-10).wasm"
echo "$sum $(wc -c < voice.wasm)"
