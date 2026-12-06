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
  source includes `CoreServices.h`, which zig's macOS headers lack; the
  cosmic build turns it off on every target, so the kernel seeds the
  DRBG, as the section on entropy below says) and
  `-DCMAKE_INSTALL_NAME_TOOL=/bin/true`. The compiler wrapper adds
  `-fno-sanitize=undefined`, drops the `-Wp,` prefix that zig rejects,
  and spells AWS-LC's `-march=armv8.4-a+sha3` (set on its SHA-3 files
  only) as `-mcpu=generic+v8.4a+sha3`.
- Mbed TLS 4.1.2 from `vendor/mbedtls`: the 63 source files that
  `build.zig` compiles, with its configuration header (since removed),
  at `-O3`. The tree has none of the `patch/mbedtls` patches except the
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
- Size: AWS-LC adds 2 to 3 MB per binary with the default build.
  Pruning the source list does not change this. The `OPENSSL_SMALL`
  build option and, on x86_64, dropping the AVX-512 assembly cut it
  (see below).

## Pruned build and size options

A test program, `shape.c`, uses the AWS-LC calls that match
cosmic's crypto surface in `core/`: TLS with SNI and ALPN callbacks,
X.509 verify and name strings, the MD5, SHA-1, SHA-2 and SHA-3 digests,
HMAC, ChaCha20-Poly1305, ECDSA and ECDH on P-256 and P-384, X25519,
Ed25519, RSA PKCS#1 v1.5 signatures, bignum modular exponentiation and
ML-KEM-768. It runs on x86_64. With the full library it is 3,318,104 B
on x86_64, 2,248,584 B on aarch64 Linux and 2,387,744 B on macOS.

Pruning by source file: a simulation of archive member resolution
(`llvm-nm` on the archives) finds the members that `shape.c` pulls in:
310 of 375 libcrypto members on x86_64, 308 of 369 on aarch64 Linux
and 303 of 363 on macOS, and 33 of 42 libssl members. Most algorithms
are in one large file, `crypto/fipsmodule/bcm.c`, so one member brings
in most of the code; why the other members are pulled in was not
traced. A build of only those objects:

- x86_64: 343 of 417 objects, 18.5 s wall and 47.9 s CPU. This build
  also drops the AVX-512 assembly, so compare it with that full build
  (54.3 s CPU, below), not with the default one.
- aarch64 Linux: 341 of 411 objects, 18.6 s wall and 48.1 s CPU.
- macOS: 336 of 405 objects, 18.1 s wall and 49.5 s CPU.

Against the matching full build, that saves 6.4 s of CPU on x86_64,
11.4 s on aarch64 Linux and 10.8 s on macOS, about 0.5 minutes for the
three. The linker drops unused sections, so the binaries keep their
size: 2,248,576 B on aarch64 Linux (8 B less) and 2,387,744 B on macOS
(the same). Wall time stays near 18 s because `bcm.c` alone takes 12 to
15 s to compile, as the Ninja logs show. With pruning, AWS-LC still
adds about 1.7 minutes of CPU over Mbed TLS for the three targets.

Size options, each a full build, with `shape.c`:

- `-DMY_ASSEMBLER_IS_TOO_OLD_FOR_512AVX=ON` (x86_64 only) drops the
  AVX-512 assembly: 2,591,896 B, 0.7 MB smaller. Build: 19.5 s wall,
  54.3 s CPU.
- `-DOPENSSL_SMALL=1`: 2,030,936 B on x86_64 (1.3 MB smaller), 1,602,776 B on
  aarch64 Linux and 1,742,416 B on macOS (about 0.65 MB smaller).
  Build: 18.0 to 19.5 s wall and 54.1 to 55.9 s CPU.

Speed on the 4-core x86_64 host, one thread, full build first, then
`OPENSSL_SMALL`, then no AVX-512:

- AES-128-GCM: 19, 7 and 6.6 GB/s.
- P-256 ECDSA sign: 68,000, 25,600 and 68,800 per second.
- P-256 ECDSA verify: 20,000, 9,000 and 20,000 per second.
- The same in all three: X25519 about 50,000 per second, ML-KEM-768
  encapsulation about 100,000 and decapsulation about 82,000, ML-DSA-65
  sign about 11,000 and verify about 30,500, SHA-256 about 1.84 GB/s
  and ChaCha20-Poly1305 about 2.4 GB/s.

So dropping the AVX-512 assembly saves 0.7 MB on x86_64 with no loss
on P-256, but AES-GCM gets about 3 times slower. `OPENSSL_SMALL` saves
the most size and makes AES-GCM about 2.7 times and P-256 2 to 3 times
slower. Neither changes the post-quantum speed. These speeds are for
x86_64 only; the arm64 speeds were not measured.

[`bin/zig.pin`]: ../../bin/zig.pin

## Entropy

cosmic compiles AWS-LC with `DISABLE_CPU_JITTER_ENTROPY` on every
target. AWS-LC then takes its opt-out entropy source
(`crypto/fipsmodule/rand/entropy/entropy_sources.c`), the one it also
takes on virtual machines that can be cloned:

- The DRBG's seed comes from `CRYPTO_sysrand`: `getrandom()` on Linux
  and `getentropy()` on macOS, the kernel's CSPRNG.
- The second source, which AWS-LC needs for its rule of two, is RDRAND
  (x86_64) or RNDR (arm64) where the CPU has it. Elsewhere it is
  `CRYPTO_sysrand` again.

CPU jitter entropy is the root AWS-LC's FIPS design wants; cosmic is
not a FIPS build, and the kernel's generator is the seed BoringSSL and
OpenSSL use too, so jitter stays off. [`testing.entropy_source()`]
names the source the library chose, and [`core/instrument_test.tl`] checks
that every core, on every target the suite runs on, says `"os"`.

[`core/instrument_test.tl`]: ../../core/instrument_test.tl
[`testing.entropy_source()`]: ../../cosmic/internal/testing.d.tl
