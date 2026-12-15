# cilium-envoy OpenSSL patches

Starting with Cilium 1.18.17, 1.19.11, and 1.20.5, `cilium-envoy` is built with upstream Envoy's `--config=openssl` against Ubuntu 22.04's system OpenSSL 3.0 (`libssl-dev`) so it dynamically loads Ubuntu Pro's `openssl-fips-module-3` at runtime.

Each `<version>/cilium/` directory carries two git patches applied to `cilium/proxy` before Bazel runs (`git am envoy-fixes.patch envoy-openssl.patch`), plus a small amount of glue in `rockcraft.yaml`.

## How the patches split up

The hunks in `envoy-openssl.patch` fall into two groups with different lifetimes:

1. OpenSSL 3.0 override: exists only because Ubuntu Pro's certified FIPS modules today are for OpenSSL 3.0 (22.04 and 24.04). We can delete these hunks once the rock moves to Ubuntu 26.04 with a Pro OpenSSL 3.5 FIPS module.
2. Jammy and Ubuntu LLVM 18 build fixes: exist only because `cilium/proxy` `v1.38` and `v1.39` compile with host LLVM 18 on `ubuntu@22.04`. These go away on Cilium 1.21 (`cilium/proxy` `main`, Envoy 1.40), which uses Envoy's hermetic LLVM toolchain.

## Patch-by-patch breakdown

### `envoy-fixes.patch` (applied to `cilium/proxy`)

- `WORKSPACE`: passes `ignore_root_user_error=True` to `envoy_dependencies_extra()`. Rockcraft runs `override-build` as `root`, which Bazel's Python rules reject otherwise. Carried on all Cilium rock versions.

### `envoy-openssl.patch` (applied to `cilium/proxy`)

| File | Group | What it does | Why it's needed | Drop when |
| --- | --- | --- | --- | --- |
| `WORKSPACE` | Both | Registers `system_openssl_repository(name = "openssl")` before `envoy_dependencies()` and adds the nested `@envoy` patch (`0011` on `v1.38`, `0009` on `v1.39`). | `envoy_http_archive` skips `@openssl` when already registered, stopping Envoy from fetching and building OpenSSL 3.5. | Move to 26.04 (and Bzlmod on Cilium 1.21) |
| `bazel/system_openssl.bzl` | OpenSSL 3.0 | Queries `dpkg-architecture -qDEB_HOST_MULTIARCH`, merges `/usr/include/openssl/*.h` and `/usr/include/<triplet>/openssl/*.h` into a flat `@openssl//:include` directory (`declare_directory`), and exposes `/usr/lib/<triplet>/lib{crypto,ssl}.so.3` as `@openssl//:libs`. | Debian/Ubuntu split OpenSSL headers across `/usr/include` and `/usr/include/<triplet>`. Parsing jammy's `opensslv.h` makes Envoy's `prefixer` emit `ossl_dlopen(3, 0)` instead of `ossl_dlopen(3, 5)`, so `cilium-envoy` loads jammy's `3.0.2` at runtime. | Move to 26.04 with Pro OpenSSL 3.5 |
| `bazel/toolchains/BUILD` | Jammy LLVM 18 | Switches both `x86_64` and `aarch64` toolchains from `-l:libstdc++.a` to `-stdlib=libc++`, `-L/usr/lib/llvm-18/lib`, and static `-l:libc++.a -l:libc++abi.a`. | Jammy's `libstdc++-12` lacks C++20 `<format>`, which `spdlog` requires in Envoy 1.39+ ([envoy#39550](https://github.com/envoyproxy/envoy/pull/39550); kept on 1.38 so the patch stays identical). Upstream `envoy.bazelrc` already selects `libc++` for local Clang builds, and `libc++-18-dev`/`libc++abi-18-dev` are installed. | Cilium 1.21 (hermetic LLVM) or 24.04+ base |

### Nested `@envoy` patch inside `envoy-openssl.patch`

Stored at `patches/0011-openssl-compat-system-openssl.patch` on `cilium/proxy` `v1.38` (`1.18.17`, `1.19.11`) and `patches/0009-openssl-compat-system-openssl.patch` on `v1.39` (`1.20.5`).

| File in `@envoy` | Group | What it does | Why it's needed | Drop when |
| --- | --- | --- | --- | --- |
| `compat/openssl/BUILD` (header list) | OpenSSL 3.0 | Removes 7 headers from `prefixed_ossl_source`'s `outs`: `byteorder.h`, `e_ostime.h`, `hpke.h`, `indicator.h`, `quic.h`, `thread.h`, `x509_acert.h`. | These headers were added in OpenSSL 3.2 to 3.5 and don't exist in OpenSSL 3.0. None of them are used by Envoy or `compat/openssl`. | Move to 26.04 with Pro OpenSSL 3.5 |
| `bazel/repo.bzl`, `bazel/toolchains.bzl` | Jammy LLVM 18 | Checks for `libLLVM-<major>.so.1` alongside `libLLVM.so.<major>.<minor>` and exports the matched soname (`LLVM_LIBLLVM_NAME`). | Upstream assumes Fedora's soname (`libLLVM.so.18.1`). Debian/Ubuntu `apt.llvm.org` packages ship `libLLVM-18.so.1`, so `prefixer` fails to link without this fallback. | Cilium 1.21 (hermetic LLVM) |
| `compat/openssl/prefixer/BUILD` | Jammy LLVM 18 | Removes the two hardcoded `-isystem external/sysroot_linux_amd64/usr/include/.../c++/13` copts. | `prefixer` links host `libclang-cpp.so.18.1` (host `libstdc++`). Hardcoding an amd64 `c++/13` sysroot breaks on jammy (`libstdc++-12`) and on arm64. | Cilium 1.21 (hermetic LLVM) |
| `compat/openssl/prefixer/prefixer.cpp`, `compat/openssl/BUILD` | Jammy LLVM 18 | Adds `--resource-dir` to `prefixer` (forwarded as `-resource-dir=...` to Clang tooling) and replaces `--include "$$CLANG_INCLUDE_DIR"` with `--resource-dir "$$(dirname "$$CLANG_INCLUDE_DIR")"`. | Passing Clang's builtin include dir via `-I` puts builtin headers in the wrong order on Ubuntu, breaking `#include_next` when `prefixer` parses OpenSSL headers. | Cilium 1.21 (hermetic LLVM) |

## `rockcraft.yaml` build glue (`cilium-envoy` part)

- `build-packages`: adds `libssl-dev` (jammy OpenSSL 3.0 headers), `dpkg-dev` (for `dpkg-architecture`), `libclang-18-dev`, and `libclang-cpp18-dev` (for `prefixer`).
- `apt-get download llvm-18-dev && dpkg -x llvm-18-dev_*.deb /`: works around an `apt.llvm.org` arm64 packaging bug where `libllvm18` declares `Breaks: llvm-18-dev (<< 1:18.1.8-8)` against its own snapshot version, causing `craft-parts` package resolution to fail on arm64. Can be moved back to `build-packages` once `apt.llvm.org` fixes the package, or dropped on Cilium 1.21.
- Unversioned `/usr/bin/{clang,llvm-ar,...}` symlinks to `/usr/lib/llvm-18/bin/*`: Bazel's `--incompatible_strict_action_env` uses `/usr/local/bin:/usr/bin:/bin`, which excludes `/usr/lib/llvm-18/bin`.
- `BAZEL_BUILD_OPTS="--config=openssl --@envoy//bazel/foreign_cc:parallel_builds=True"`: enables Envoy's OpenSSL build and parallelizes `foreign_cc` builds.
- Post-install version gate: fails the build if `cilium-envoy --version` does not contain `OpenSSL` or still contains `BoringSSL`.

## Carrying the patch forward on new Cilium releases

### Patch bumps inside 1.18, 1.19, or 1.20 (same `cilium/proxy` branch)

1. Copy `<old>/` to `<new>/` and update the Cilium `source-tag`, `version`, and `cilium-envoy` `source-commit` (from upstream `images/cilium/Dockerfile`).
2. Check if `cilium/proxy`'s `patches/` count changed; renumber the nested `@envoy` patch (`0011` or `0009`) in `WORKSPACE` if needed.
3. Verify the patch applies cleanly before pushing (shallow clone `cilium/proxy` at `source-commit` and `envoyproxy/envoy` at `ENVOY_SHA`, then run `git am` + `git apply --check`).

### Cilium 1.21 and later (`cilium/proxy` `main`, Envoy 1.40+)

`cilium/proxy` `main` switches to Bzlmod (`MODULE.bazel`) and Envoy's hermetic LLVM toolchain:

- Drop all Jammy LLVM 18 hunks (`bazel/toolchains/BUILD`, `bazel/repo.bzl`, `bazel/toolchains.bzl`, `compat/openssl/prefixer/*`, `llvm-18-dev` unpack, `/usr/bin` symlinks).
- If the rock is still on OpenSSL 3.0 (22.04 or 24.04):
  - Replace the `WORKSPACE` override with a Bzlmod `local_path_override(module_name = "openssl", ...)` exposing `:include`, `:libs`, `:crypto`, `:ssl`, `:openssl`, and `:parallel_builds` (same pattern as [openshift-service-mesh/proxy](https://github.com/openshift-service-mesh/proxy/tree/master/ossm/openssl)).
  - Re-check `compat/openssl/BUILD`'s `prefixed_ossl_source` `outs` against OpenSSL 3.0 headers (Envoy 1.40.2 still has the same seven 3.2+ headers, but later releases may add more).
  - Disable `envoy.reloadable_features.pqc_default_ecdh_curves` (Envoy 1.40 adds `X25519MLKEM768` to default ECDH curves, which OpenSSL 3.0 rejects).
- Once the rock moves to Ubuntu 26.04 with a Pro OpenSSL 3.5 FIPS module, delete `envoy-openssl.patch` completely and keep only `BAZEL_BUILD_OPTS="--config=openssl"` and the version gate.

## Verifying a built image

`tests/sanity/test_cilium_rock.py` (`test_envoy_openssl`) runs automatically in CI for any rock whose `rockcraft.yaml` sets `--config=openssl`. To check an image locally:

```bash
docker run --rm --entrypoint /usr/bin/cilium-envoy <image> --version
# Expected: .../Distribution/RELEASE/OpenSSL (no BoringSSL)

docker run --rm -e LD_DEBUG=libs --entrypoint /usr/bin/cilium-envoy <image> --version 2>&1 \
  | grep -E 'calling init:.*lib(crypto|ssl)'
# Expected: /lib/<triplet>/libcrypto.so.3 and /lib/<triplet>/libssl.so.3
```
