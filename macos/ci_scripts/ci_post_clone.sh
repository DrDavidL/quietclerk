#!/bin/bash
# Xcode Cloud: install the Rust toolchain named in rust-toolchain.toml.
# Xcode Cloud finds this script only because ci_scripts/ sits next to QuietClerk.xcodeproj.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# rustup-init is downloaded from its versioned archive and checked against a hash committed here,
# so a changed installer fails the build instead of running.
RUSTUP_VERSION="1.29.3"
case "$(uname -m)" in
  arm64)
    RUSTUP_TARGET="aarch64-apple-darwin"
    RUSTUP_SHA256="63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f"
    ;;
  x86_64)
    RUSTUP_TARGET="x86_64-apple-darwin"
    RUSTUP_SHA256="bc107f1fb0228de7fa32413c89c1b305cea9cd256e94b01150cd054128145429"
    ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
export PATH="$CARGO_HOME/bin:$PATH"

if ! command -v rustup >/dev/null 2>&1; then
  echo "Installing rustup ${RUSTUP_VERSION} (${RUSTUP_TARGET})"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl --proto '=https' --tlsv1.2 -sSfL -o "$tmp/rustup-init" \
    "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/${RUSTUP_TARGET}/rustup-init"
  echo "${RUSTUP_SHA256}  $tmp/rustup-init" | shasum -a 256 -c -
  chmod +x "$tmp/rustup-init"
  "$tmp/rustup-init" -y --no-modify-path --default-toolchain none
  # Keep the pinned rustup; it would otherwise update itself on the next toolchain install.
  rustup set auto-self-update disable
fi

# Installs the channel and targets listed in rust-toolchain.toml.
cd "$REPO_ROOT"
rustup toolchain install
rustc --version
