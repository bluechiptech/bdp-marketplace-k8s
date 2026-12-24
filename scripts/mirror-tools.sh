#!/usr/bin/env bash
# Mirror the third-party tools/* images listed in images/tools-manifest.txt
# into a target registry with `crane cp` — digest-preserving, so the sha256
# pins in charts/bdp/values.yaml stay valid in the mirror.
#
# Default mode copies from the marketplace ACR (the registry of record).
# --from-upstream instead copies from the public upstream refs in column 2 —
# the reproducible, registry-agnostic replacement for the old undocumented
# `az acr import` procedure (works for populating ACR itself too). NOTE that
# upstream tags can move; the ACR->target mode is what guarantees the exact
# pinned digests, which is why it is the default.
#
# --missing-only copies only the entries the target does not hold yet and
# leaves every existing one alone, so it never moves a tag and can be run at
# any time. An entry it cannot check (registry unreachable, login refused) is
# reported and left alone too, never copied over on a guess.
# With --from-upstream it is how a newly listed image gets into the
# ACR, and scripts/release.sh runs exactly that before it mirrors anywhere:
#
#     az acr login -n bdpmarketplace
#     scripts/mirror-tools.sh --from-upstream --missing-only bdpmarketplace.azurecr.io
#
# It needs only a registry login that may push (the one `docker push` uses),
# not the Azure sign-in in a browser that `az acr import` asks for. Without
# crane it falls back to docker pull/tag/push. That copies this machine's CPU
# architecture only and cannot keep a digest, so the fallback is limited to
# --missing-only and to entries listed by tag.
#
# Usage: mirror-tools.sh [--from-upstream] [--missing-only] <target-registry>
#   e.g. mirror-tools.sh ghcr.io/bluechiptech
# Env:  ACR   source registry for the default mode (default bdpmarketplace.azurecr.io)
#       CRANE_OPTS   extra flags for every crane call (e.g. --insecure)
set -euo pipefail

USAGE="usage: mirror-tools.sh [--from-upstream] [--missing-only] <target-registry>"
FROM_UPSTREAM=0
MISSING_ONLY=0
TARGET=""
for arg in "$@"; do
  case "$arg" in
    --from-upstream) FROM_UPSTREAM=1 ;;
    --missing-only)  MISSING_ONLY=1 ;;
    -*) echo "unknown flag $arg" >&2; echo "$USAGE" >&2; exit 1 ;;
    *)  TARGET="$arg" ;;
  esac
done
[ -n "$TARGET" ] || { echo "$USAGE" >&2; exit 1; }
SRC_REG="${ACR:-bdpmarketplace.azurecr.io}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MANIFEST="$HERE/../images/tools-manifest.txt"
CRANE_OPTS="${CRANE_OPTS:-}"

if command -v crane >/dev/null 2>&1; then
  TOOL=crane
elif [ "$MISSING_ONLY" = 1 ] && command -v docker >/dev/null 2>&1; then
  TOOL=docker
  # `docker manifest` was an opt-in feature of older docker CLIs.
  export DOCKER_CLI_EXPERIMENTAL=enabled
  echo "NOTE: crane not found -- using docker, which copies this machine's CPU architecture only." >&2
else
  echo "ERROR: crane not found on PATH (docker is accepted only with --missing-only)." >&2
  exit 1
fi

# Is this reference in its registry?  0 = yes, 1 = no, 2 = could not find out
# (LOOKUP_ERR then holds what the registry said). Only an answer that says the
# image is unknown counts as "no": a timeout or a refused login is not proof
# that a tag is free to be written.
LOOKUP_ERR=""
lookup() {
  local out
  if [ "$TOOL" = crane ]; then
    # shellcheck disable=SC2086
    out="$(crane $CRANE_OPTS digest "$1" 2>&1)" && return 0
  else
    out="$(docker manifest inspect "$1" 2>&1)" && return 0
  fi
  case "$out" in
    *MANIFEST_UNKNOWN*|*NAME_UNKNOWN*|*"manifest unknown"*|*"name unknown"*|*"no such manifest"*|*"not found"*)
      return 1 ;;
  esac
  LOOKUP_ERR="$(printf '%s' "$out" | tail -n 1)"
  return 2
}

crane_copy() {
  local s d
  # shellcheck disable=SC2086
  crane $CRANE_OPTS cp "$1" "$2" || return 1
  # shellcheck disable=SC2086
  s="$(crane $CRANE_OPTS digest "$1")" || return 1
  # shellcheck disable=SC2086
  d="$(crane $CRANE_OPTS digest "$2")" || return 1
  if [ "$s" != "$d" ]; then
    echo "FAIL: digest mismatch ($s vs $d)" >&2
    return 1
  fi
}

docker_copy() {
  local had=0
  docker image inspect "$1" >/dev/null 2>&1 && had=1
  docker pull -q "$1" >/dev/null || return 1
  docker tag "$1" "$2" || return 1
  docker push -q "$2" >/dev/null || return 1
  # Leave the machine as it was found: these images are large, and nothing
  # here needs them once they are in the registry. A copy that was already on
  # the machine before the pull is somebody else's and stays.
  docker rmi "$2" >/dev/null 2>&1 || true
  if [ "$had" = 0 ]; then
    docker rmi "$1" >/dev/null 2>&1 || true
  fi
}

fail=0 copied=0 present=0
while read -r ref upstream <&3; do
  case "$ref" in ''|\#*) continue ;; esac

  if [ "$FROM_UPSTREAM" = 1 ]; then
    src="$upstream"
  else
    src="$SRC_REG/$ref"
  fi

  # `have` is what a pod actually pulls; `dst` is where the copy is written.
  case "$ref" in
    *@sha256:*)
      # digest-pinned entry: give the copy a derived tag so it is browsable
      repo="${ref%%@*}"; dig="${ref##*@}"
      dst="$TARGET/$repo:mirror-$(echo "$dig" | cut -c8-19)"
      have="$TARGET/$repo@$dig"
      ;;
    *)
      dst="$TARGET/$ref"
      have="$dst"
      ;;
  esac

  if [ "$MISSING_ONLY" = 1 ]; then
    state=0
    lookup "$have" || state=$?
    if [ "$state" = 0 ]; then
      present=$((present + 1))
      continue
    fi
    if [ "$state" = 2 ]; then
      echo "FAIL: could not check $have, so it was left alone: $LOOKUP_ERR" >&2
      fail=1
      continue
    fi
  fi

  if [ -z "$src" ]; then
    echo "FAIL: $ref has no upstream in column 2 of $(basename "$MANIFEST")" >&2
    fail=1
    continue
  fi
  if [ "$TOOL" = docker ] && [ "$have" != "$dst" ]; then
    echo "FAIL: $ref is pinned by digest and docker cannot keep one -- install crane for this entry" >&2
    fail=1
    continue
  fi

  echo "== $src -> $dst"
  if ! "${TOOL}_copy" "$src" "$dst"; then
    echo "FAIL: could not copy $ref" >&2
    fail=1
    continue
  fi
  # A copy that succeeded can still miss: an upstream tag that has moved since
  # the digest was pinned lands under a different digest than the one pulled.
  if ! lookup "$have"; then
    echo "FAIL: copied $src, but $have is still not there (has the upstream tag moved?)" >&2
    fail=1
    continue
  fi
  copied=$((copied + 1))
done 3< "$MANIFEST"

if [ "$fail" != 0 ]; then
  echo "FAILED: not every tools/* image reached $TARGET -- see the FAIL lines above." >&2
  exit 1
fi
if [ "$MISSING_ONLY" = 1 ]; then
  echo "OK: $TARGET holds every tools/* image in the manifest ($copied copied, $present already there)"
else
  echo "OK: tools/* mirrored to $TARGET with digests preserved"
fi
