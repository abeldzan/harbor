#!/bin/sh
# Downloads the docker CLI and its compose and buildx plugins for Apple silicon into build/bin, checked against
# pinned SHA-256s; bundle.sh puts them in the app, so Harbor works on a Mac with no other Docker installed.
set -eu
cd "$(dirname "$0")/.."
DOCKER=29.10.2 COMPOSE=5.8.1 BUILDX=0.39.1
OUT=build/bin TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
get() {  # url sha256 file
  curl -fsSL "$1" -o "$TMP/$3"
  echo "$2  $TMP/$3" | shasum -a 256 -c - >/dev/null || { echo "$3: checksum mismatch ($1)" >&2; exit 1; }
}
get "https://download.docker.com/mac/static/stable/aarch64/docker-$DOCKER.tgz" \
  d014808f55a299eb8f61c8c13c47fc673bf8092a92ff87c48b33dc975fe895f6 docker.tgz
get "https://github.com/docker/compose/releases/download/v$COMPOSE/docker-compose-darwin-aarch64" \
  775ddf9cfad37b21a29dd83707481d3806c2a83ed2139bc5f19543857d341d81 docker-compose
get "https://github.com/docker/buildx/releases/download/v$BUILDX/buildx-v$BUILDX.darwin-arm64" \
  7a7f10602f0826d36b046e8db012b4cbfaa4ba56f9d2a5d374fe5bb7ae864fc4 docker-buildx
tar xzf "$TMP/docker.tgz" -C "$TMP" docker/docker
mkdir -p "$OUT"
mv "$TMP/docker/docker" "$TMP/docker-compose" "$TMP/docker-buildx" "$OUT/"
chmod +x "$OUT/docker" "$OUT/docker-compose" "$OUT/docker-buildx"
echo "docker $DOCKER, compose $COMPOSE, buildx $BUILDX in $OUT"
