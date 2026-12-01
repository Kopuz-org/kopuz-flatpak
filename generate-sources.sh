#!/usr/bin/env bash
# Usage: generate-sources.sh. Regenerates the offline sources for the kopuz commit moe.kopuz.kopuz.json builds:
# cargo-sources.json from both the daemon's and the GPUI app's Cargo.lock, librusty.json for the v8 crate, and
# rust-toolchain.json for the toolchain rust-toolchain.toml pins, wasm32-wasip2 included for the bundled plugins.
set -euo pipefail

DIST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
MANIFEST="$DIST_DIR/moe.kopuz.kopuz.json"
WORKDIR=$(mktemp -d -t kopuz-flatpak-XXXXXX)
trap 'rm -rf "$WORKDIR"' EXIT

main_source() {
  jq -er ".modules[] | select(type == \"object\" and .name == \"kopuz\") | .sources[]
    | select(type == \"object\" and .type == \"git\") | .$1" "$MANIFEST"
}

REPO_DIR="$WORKDIR/kopuz"
git clone --no-checkout "$(main_source url)" "$REPO_DIR"
git -C "$REPO_DIR" checkout --detach "$(main_source commit)"
git -C "$REPO_DIR" submodule update --init --depth 1 apps/kopuz

python3 -m venv "$WORKDIR/venv"
"$WORKDIR/venv/bin/pip" install --quiet flatpak-cargo-generator
"$WORKDIR/venv/bin/flatpak-cargo-generator" "$REPO_DIR/Cargo.lock" -o "$WORKDIR/daemon.json"
"$WORKDIR/venv/bin/flatpak-cargo-generator" "$REPO_DIR/apps/kopuz/Cargo.lock" -o "$WORKDIR/app.json"

if [[ "$(jq -c '[.[] | select(.dest == "cargo")]' "$WORKDIR/daemon.json")" != \
  "$(jq -c '[.[] | select(.dest == "cargo")]' "$WORKDIR/app.json")" ]]; then
  echo "generate-sources.sh: the two lockfiles need different cargo configs; merge them by hand" >&2
  exit 1
fi

jq -s 'add
  | reduce .[] as $s ({seen: {}, out: []};
      ([$s.type, $s.dest, ($s["dest-filename"] // "")] | tostring) as $key
      | if .seen[$key] then . else .seen[$key] = true | .out += [$s] end)
  | .out' "$WORKDIR/daemon.json" "$WORKDIR/app.json" >"$DIST_DIR/cargo-sources.json"

lock_version() {
  awk -v name="$1" '$0 == "name = \"" name "\"" { found = 1; next } found && /^version = / { gsub(/"/, "", $3); print $3; exit }' \
    "$REPO_DIR/Cargo.lock"
}

v8_version=$(lock_version v8)
[[ -n "$v8_version" ]] || { echo "generate-sources.sh: no v8 in Cargo.lock" >&2; exit 1; }
rust_version=$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$REPO_DIR/rust-toolchain.toml")
[[ -n "$rust_version" ]] || { echo "generate-sources.sh: no channel in rust-toolchain.toml" >&2; exit 1; }

sha256_of() {
  curl -fsSL "$1" -o "$WORKDIR/download"
  shasum -a 256 "$WORKDIR/download" | awk '{ print $1 }'
}

{
  for arch in x86_64 aarch64; do
    url="https://github.com/denoland/rusty_v8/releases/download/v$v8_version/librusty_v8_release_$arch-unknown-linux-gnu.a.gz"
    jq -n --arg url "$url" --arg sha256 "$(sha256_of "$url")" --arg arch "$arch" \
      '{type: "file", url: $url, sha256: $sha256, "dest-filename": "librusty.a.gz", "only-arches": [$arch]}'
  done
} | jq -s . >"$DIST_DIR/librusty.json"

rust_dist() {
  local file=$1
  curl -fsSL "https://static.rust-lang.org/dist/$file.sha256" | awk '{ print $1 }'
}

{
  for arch in x86_64 aarch64; do
    file="rust-$rust_version-$arch-unknown-linux-gnu.tar.xz"
    jq -n --arg url "https://static.rust-lang.org/dist/$file" --arg sha256 "$(rust_dist "$file")" --arg arch "$arch" \
      '{type: "archive", url: $url, sha256: $sha256, dest: "rust", "only-arches": [$arch]}'
  done
  file="rust-std-$rust_version-wasm32-wasip2.tar.xz"
  jq -n --arg url "https://static.rust-lang.org/dist/$file" --arg sha256 "$(rust_dist "$file")" \
    '{type: "archive", url: $url, sha256: $sha256, dest: "rust-std-wasm32-wasip2"}'
} | jq -s . >"$DIST_DIR/rust-toolchain.json"

echo "generate-sources.sh: sources for $(main_source tag) at v8 $v8_version, Rust $rust_version"
