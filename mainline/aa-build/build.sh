#!/bin/sh
# mainline/aa-build/build.sh [aa-proxy-rs git ref, default 35a266d = upstream main with all our PRs]
#   -> mainline/aa-build/out/aa-proxy-rs (static armv7 musl, rustls only). Upstream as is: our PRs #150-#152, the
#   USB waits before io_loop (#155) and the optional openssl backend (#156) are all merged, so patches/ is empty.
#   A patches/*.patch there would go on top (the build stops on one that fails).
set -eu
OPT=${OPT:-s}
D=$(cd "$(dirname "$0")" && pwd); REF=${1:-35a266dd31d2b2085053963de4ec38cf7b8dd0fe}
docker build -q -t u2ac-aa-build "$D" >/dev/null
mkdir -p "$D/out" "$D/patches"
docker run --rm -v u2ac-aa-src:/src -v u2ac-aa-cargo:/usr/local/cargo/registry -v "$D/out:/out" -v "$D/patches:/patches:ro" u2ac-aa-build sh -c "
  set -e
  [ -d /src/aa-proxy-rs/.git ] || git clone -q https://github.com/aa-proxy/aa-proxy-rs /src/aa-proxy-rs
  # clean tree at REF: checkout -f resets tracked files, clean removes files a previous build's patches
  # added (target/ is ignored, so it stays)
  cd /src/aa-proxy-rs && git fetch -q --tags origin && git checkout -q -f $REF && git clean -qfd && git log -1 --format='%h %cd %s'
  # openssl is an optional dep behind the default openssl-backend feature (upstream #156): --no-default-features
  # below drops it, so this rustls-only build never compiles or links openssl (no vendored build needed).
  for p in /patches/*.patch; do [ -f \"\$p\" ] || continue; git apply \"\$p\" || { echo \"PATCH FAILED: \${p##*/}\"; exit 1; }; echo \"applied \${p##*/}\"; done
  # U2AC: rustls on ring only (ring is already linked); drops the aws-lc-rs backend (~MBs of C crypto)
  [ \"\${RUSTLS_RING:-1}\" = 1 ] && sed -i 's|^rustls = { version = \"0.23\" }|rustls = { version = \"0.23\", default-features = false, features = [\"ring\", \"std\", \"tls12\", \"logging\"] }|' Cargo.toml
  grep '^rustls = ' Cargo.toml
  [ \"\${RUSTLS_RING:-1}\" = 1 ] && sed -i 's/rustls::crypto::{aws_lc_rs, CryptoProvider}/rustls::crypto::{ring as aws_lc_rs, CryptoProvider}/' src/ssl_rustls.rs && grep -n 'ring as aws_lc_rs' src/ssl_rustls.rs
  # zig's compiler-rt provides __atomic_*; the build asks for -latomic, so give it an empty archive
  mkdir -p /tmp/atomic && python3 -m ziglang ar rcs /tmp/atomic/libatomic.a
  export RUSTFLAGS=\"-L/tmp/atomic -C target-cpu=cortex-a7 ${RUSTFLAGS_EXTRA:-}\"
  export CFLAGS_armv7_unknown_linux_musleabihf=\"${CFLAGS_EXTRA:-}\"
  export CARGO_PROFILE_RELEASE_OPT_LEVEL=${OPT:-s} CARGO_PROFILE_RELEASE_LTO=true CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
  cargo zigbuild --release --no-default-features --target armv7-unknown-linux-musleabihf 2>&1 | tail -15
  cp target/armv7-unknown-linux-musleabihf/release/aa-proxy-rs /out/aa-proxy-rs
  ls -l /out/aa-proxy-rs; file /out/aa-proxy-rs || true"
