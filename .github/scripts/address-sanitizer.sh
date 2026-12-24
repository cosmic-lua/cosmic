#!/bin/sh
# Installs, as root on Ubuntu 24.04 (x86_64), AddressSanitizer's runtime at
# the path `bin/zig build sanitized -Daddress-sanitizer=PATH` links, which zig
# ships none of, and the llvm-symbolizer on PATH that names a report's
# functions. fuzz.yml's container takes both from the dated snapshot of the
# archive its image is made from (ci/images/ubuntu/Dockerfile). The image does
# not hold them, since every other job would then load them too:
#
#     /usr/lib/llvm-18/lib/clang/18/lib/linux/libclang_rt.asan-x86_64.a
set -eu

sources=/etc/apt/sources.list.d/ubuntu.sources
sed -i 's/^Components: main$/Components: main universe/' "$sources"
apt-get -o Acquire::Retries=5 update
DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y --no-install-recommends libclang-rt-18-dev llvm-18
ln -sf /usr/lib/llvm-18/bin/llvm-symbolizer /usr/local/bin/llvm-symbolizer
