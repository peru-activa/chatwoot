#!/usr/bin/env bash
# CARRERA: builds chatwoot-carrera:<tag> = official CE image + files this fork adds or changes
# relative to the upstream base tag (runtime paths only: app, config, db, lib).
#   docker/carrera/build.sh v4.20.3 v4.20.3-carrera.1 [git-ref]
set -euo pipefail
BASE_TAG="$1"; IMAGE_TAG="$2"; REF="${3:-HEAD}"
ROOT="$(git rev-parse --show-toplevel)"
CTX="$(mktemp -d)"; trap 'rm -rf "$CTX"' EXIT
deleted="$(git -C "$ROOT" diff --name-only --diff-filter=DR "$BASE_TAG" "$REF" -- app config db lib)"
[ -z "$deleted" ] || { echo "deleted/renamed upstream files need a full image build: $deleted" >&2; exit 1; }
mkdir -p "$CTX/overlay"
git -C "$ROOT" diff --name-only --diff-filter=AM "$BASE_TAG" "$REF" -- app config db lib \
  | grep -v '/\.rubocop\.yml$' | xargs git -C "$ROOT" archive --format=tar "$REF" | tar -x -C "$CTX/overlay"
cp "$ROOT/docker/carrera/Dockerfile" "$CTX/"
echo ">> overlay files:"; (cd "$CTX/overlay" && find . -type f | sort)
docker build --build-arg BASE_IMAGE="chatwoot/chatwoot:${BASE_TAG}-ce" \
  --build-arg CARRERA_REVISION="$(git -C "$ROOT" rev-parse "$REF")" -t "chatwoot-carrera:${IMAGE_TAG}" "$CTX"
