# cilium-envoy OpenSSL patches

From Cilium 1.18.17, 1.19.11, and 1.20.5 onward, we build `cilium-envoy` with upstream Envoy's `--config=openssl` against Ubuntu 22.04's system OpenSSL 3.0 instead of BoringSSL, so Envoy shares the rock's Ubuntu Pro FIPS module with the Go components.

Each `<version>/cilium/` directory applies two patches to `cilium/proxy`: `envoy-fixes.patch` (lets Bazel's Python rules run as `root` inside Rockcraft) and `envoy-openssl.patch`. The hunks in `envoy-openssl.patch` exist for two separate reasons with different lifetimes.

## OpenSSL 3.0 compatibility

Upstream Envoy's `--config=openssl` builds against OpenSSL 3.5 headers, which makes its code generator require `libcrypto` 3.5+ at runtime even though Envoy only calls OpenSSL 3.0 functions. Ubuntu Pro's certified FIPS modules today are for OpenSSL 3.0 (22.04 and 24.04), so we override Envoy's `@openssl` dependency to build against jammy's system OpenSSL 3.0 instead:

- System OpenSSL override (`WORKSPACE`, `bazel/system_openssl.bzl`): points `@openssl` at jammy's OpenSSL 3.0 headers and shared libraries so Envoy's generated loader accepts `libcrypto` 3.0 at runtime. Also flattens Debian/Ubuntu's split `/usr/include` and `/usr/include/<triplet>` header layout into one directory for Envoy's prefixer.
- OpenSSL header list (`compat/openssl/BUILD` in `@envoy`): drops seven OpenSSL 3.2+ headers from the prefixer outputs that don't exist in 3.0 and aren't used by Envoy.

We can delete this whole group once Ubuntu Pro publishes a 26.04 OpenSSL 3.5 FIPS module and we move the rock base to 26.04.

## Jammy and Ubuntu LLVM 18 workarounds

`cilium/proxy` `v1.38` and `v1.39` build with host LLVM 18 on `ubuntu@22.04`, while upstream Envoy's OpenSSL build assumes a newer Fedora/hermetic toolchain:

- `libc++` switch (`bazel/toolchains/BUILD`): jammy's `libstdc++-12` lacks C++20 `<format>`, which `spdlog` needs from Envoy 1.39 onward ([envoy#39550](https://github.com/envoyproxy/envoy/pull/39550); kept on 1.38 so the patch stays identical).
- `libLLVM` discovery (`bazel/repo.bzl`, `bazel/toolchains.bzl` in `@envoy`): upstream assumes Fedora's `libLLVM.so.18.1` soname; Ubuntu's `apt.llvm.org` packages ship `libLLVM-18.so.1`.
- Prefixer sysroot and builtin headers (`compat/openssl/prefixer/*`, `compat/openssl/BUILD` in `@envoy`): upstream hardcodes amd64 `c++/13` sysroot flags (breaks on jammy's `libstdc++-12` and on arm64) and passes Clang's builtin include directory with `-I`, which breaks `#include_next` ordering on Ubuntu.
- `rockcraft.yaml` workarounds: `llvm-18-dev` is unpacked directly with `dpkg -x` because `apt.llvm.org`'s arm64 `libllvm18` currently declares a `Breaks` against its own `llvm-18-dev`, and `/usr/lib/llvm-18/bin/*` are symlinked into `/usr/bin` because Bazel's strict `PATH` excludes `/usr/lib/llvm-18/bin`.

All of these go away on Cilium 1.21 (`cilium/proxy` `main`, Envoy 1.40+), which switches to Envoy's hermetic LLVM toolchain.

## Carrying this forward

- Patch bumps in 1.18, 1.19, or 1.20: keep the same patch; only check whether `cilium/proxy`'s `patches/` numbering shifted for the nested `@envoy` patch.
- Cilium 1.21+ (Envoy 1.40+, Bzlmod): drop every Jammy/LLVM 18 workaround above. If we're still on OpenSSL 3.0, replace the `WORKSPACE` override with a Bzlmod `local_path_override` for `openssl` (like [openshift-service-mesh/proxy](https://github.com/openshift-service-mesh/proxy/tree/master/ossm/openssl)), re-check `compat/openssl/BUILD` for any newly added OpenSSL 3.2+ headers, and disable `envoy.reloadable_features.pqc_default_ecdh_curves` (Envoy 1.40 adds `X25519MLKEM768` by default, which OpenSSL 3.0 doesn't support).
- Ubuntu 26.04 with Pro FIPS: delete `envoy-openssl.patch` completely and keep only `--config=openssl`.
