# AWS-LC as the TLS and crypto library: build cost

This note measures what AWS-LC costs to build and to ship, against the
Mbed TLS that cosmic vendors. It answers one question: what does
post-quantum TLS (an ML-KEM hybrid key exchange and ML-DSA certificates)
cost if cosmic replaces Mbed TLS with AWS-LC? It does not change the
build.

## What was built

- AWS-LC at commit `4eecb79` (main, 2026-12-04), full `crypto` and `ssl`
  targets, nothing pruned. CMake with Ninja drives `zig cc` and
  `zig c++` from [`bin/zig.pin`] (0.17.0), with the pre-generated assembly
  and no Go or Perl:

  ```text
  -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF -DBUILD_TOOL=OFF
  -DDISABLE_GO=ON -DDISABLE_PERL=ON
  ```

  macOS also needs `-DDISABLE_CPU_JITTER_ENTROPY=ON` (the jitter entropy
  source includes `CoreServices.h`, which zig's macOS headers lack) and
  `-DCMAKE_INSTALL_NAME_TOOL=/bin/true`. The compiler wrapper adds
  `-fno-sanitize=undefined`, drops the `-Wp,` prefix that zig rejects,
  and spells AWS-LC's `-march=armv8.4-a+sha3` (set on its SHA-3 files
  only) as `-mcpu=generic+v8.4a+sha3`.
- Mbed TLS 4.1.2 from `vendor/mbedtls`: the 63 source files that
  `build.zig` compiles, with [`core/mbedtls_cosmic_config.h`], at `-O3`.
  The tree has none of the `patch/mbedtls` patches except the
  `_DARWIN_C_SOURCE` define on macOS. So the arm64 times include the
  `arm_neon.h` parse that patch 01 removes.
- Targets and CPU flags as `build.zig` sets them: `x86_64-linux-musl`
  (`x86_64_v3`), `aarch64-linux-musl` (`generic+v8_2a+dotprod+fullfp16`)
  and `aarch64-macos` (`apple_m1`).
- Each build uses an empty zig cache and 4 jobs on a 4-core Linux host.

## Results

AWS-LC builds on all three targets with no change to its source. Every
number below is one cold build.

Build time, wall and CPU:

- AWS-LC: 20.3 s wall and 57.2 s CPU on x86_64; 21.6 s and 59.5 s on
  aarch64 Linux; 20.7 s and 60.3 s on macOS. 408 to 420 compile steps.
- Mbed TLS: 2.2 s wall and 7.1 s CPU on x86_64; 5.1 s and 17.8 s on
  aarch64 Linux; 5.1 s and 18.2 s on macOS.

AWS-LC takes about 8 times the compile CPU of Mbed TLS on x86_64 and
about 3.3 times on arm64. The difference is 42 to 50 s of CPU per
target, about 2.2 minutes for the three.

Binary size: each library links into a test program that does a
loopback TLS 1.3 handshake, client and server in one process, with the
client verifying the certificate. Linked with section garbage
collection and stripped:

- AWS-LC: 3,308,200 B on x86_64, 2,239,560 B on aarch64 Linux,
  2,386,568 B on macOS.
- Mbed TLS: 380,048 B on x86_64, 367,728 B on aarch64 Linux,
  327,640 B on macOS.

AWS-LC adds about 2.9 MB to an x86_64 binary and about 1.9 to 2.1 MB to
an arm64 one. The two programs differ in scope: the AWS-LC one also
generates an ML-DSA key, signs a certificate with it and runs a second
handshake, so it links ML-DSA and X.509 signing that the Mbed TLS one
does not. A symbol breakdown of the unstripped x86_64 program puts
about 12 KB in the C++ runtime and about 180 KB in libssl; libcrypto is
the rest. libssl is C++, but it pulls in almost none of libc++.

## Post-quantum handshake

On x86_64 the AWS-LC program runs two handshakes with the library's
defaults, the client limited to TLS 1.3:

- A P-256 leaf from cosmic's `testdata/tls`: group X25519MLKEM768
  (`0x11ec`), signature `ecdsa_sha256`, cipher `TLS_AES_128_GCM_SHA256`.
- An ML-DSA-65 key and a self-signed certificate made at run time:
  group X25519MLKEM768, signature `mldsa65` (`0x0905`).

The hybrid ML-KEM group is the default, so a client gets it with no
configuration. The arm64 and macOS programs link but were not run,
because the host has no emulator.

## Reading the numbers

- Build cost: a cold AWS-LC build adds about 2.2 minutes of CPU for the
  three targets.
- Size: AWS-LC adds 2 to 3 MB per binary. This is the full library;
  the effect of pruning its source list, as `build.zig` does for Mbed
  TLS, is not measured.

[`bin/zig.pin`]: ../../bin/zig.pin
[`core/mbedtls_cosmic_config.h`]: ../../core/mbedtls_cosmic_config.h
