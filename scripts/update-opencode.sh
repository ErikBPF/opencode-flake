#!/usr/bin/env bash
set -euo pipefail

readonly UPSTREAM_REPO="anomalyco/opencode"
readonly UPSTREAM_API="https://api.github.com/repos/${UPSTREAM_REPO}/releases"

log() { printf '[opencode-update] %s\n' "$*" >&2; }
die() { printf '[opencode-update] ERROR: %s\n' "$*" >&2; exit 2; }

usage() {
  cat <<'USAGE'
Usage: scripts/update-opencode.sh [OPTIONS]

Options:
  --check          Exit 1 if an upstream opencode release is newer
  --version VER    Update to a specific version, e.g. 1.17.9
  --help           Show this help
USAGE
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "$1 is required"
}

current_version() {
  nix eval --raw .#opencode.version
}

releases_page() {
  local page="$1"
  if [ -n "${GH_TOKEN:-}" ]; then
    gh api "repos/${UPSTREAM_REPO}/releases?per_page=100&page=${page}"
  elif command -v gh >/dev/null 2>&1; then
    gh api "repos/${UPSTREAM_REPO}/releases?per_page=100&page=${page}" 2>/dev/null \
      || curl -fsSL "${UPSTREAM_API}?per_page=100&page=${page}"
  else
    curl -fsSL "${UPSTREAM_API}?per_page=100&page=${page}"
  fi
}

# Upstream published the v2 release stream alongside v1; this package still
# builds the v1 source tree, so pick the newest v1.* release explicitly.
latest_release_json() {
  local page=1 batch match
  while [ "$page" -le 10 ]; do
    batch="$(releases_page "$page")" || return 2
    match="$(printf '%s\n' "$batch" | jq -c \
      '[.[] | select(.tag_name | test("^v1\\.[0-9]+\\.[0-9]+$"))][0] // empty')"
    if [ -n "$match" ]; then
      printf '%s\n' "$match"
      return 0
    fi
    page=$((page + 1))
  done
  die "no v1 release found upstream"
}

latest_version() {
  latest_release_json | jq -r '.tag_name' | sed -n 's/^v//p'
}

release_url() {
  latest_release_json | jq -r '.html_url'
}

restore_on_failure() {
  local status=$?
  if [ "$status" -ne 0 ] && [ -n "${TMPDIR_UPDATE:-}" ] && [ -d "$TMPDIR_UPDATE" ]; then
    cp "$TMPDIR_UPDATE/package.nix" packages/opencode/package.nix
  fi
  exit "$status"
}

main() {
  local check_only=false
  local target=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --check) check_only=true; shift ;;
      --version) target="$2"; shift 2 ;;
      --help) usage; exit 0 ;;
      *) die "unknown option: $1" ;;
    esac
  done

  [ -f flake.nix ] && [ -f packages/opencode/package.nix ] || die "run from opencode-flake root"
  need nix
  need jq
  need cp

  local current latest url
  current="$(current_version)"
  if [ -n "$target" ]; then
    latest="$target"
    url="https://github.com/${UPSTREAM_REPO}/releases/tag/v${target}"
  else
    latest="$(latest_version)"
    url="$(release_url)"
  fi

  [[ "$latest" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "latest version is malformed: $latest"

  log "current: $current"
  log "latest:  $latest"
  log "release: $url"

  if [ "$current" = "$latest" ]; then
    log "already up to date"
    exit 0
  fi

  if [ "$check_only" = true ]; then
    log "update available: $current -> $latest"
    exit 1
  fi

  # Only the mutation path needs nix-update; --check must work on a runner
  # that has nothing but nix (broke codex-flake's scheduled check 2026-07-02).
  need nix-update

  TMPDIR_UPDATE="$(mktemp -d)"
  export TMPDIR_UPDATE
  trap restore_on_failure EXIT
  cp packages/opencode/package.nix "$TMPDIR_UPDATE/package.nix"

  nix-update opencode --version "$latest" --flake \
    --subpackage node_modules \
    --override-filename packages/opencode/package.nix
  trap - EXIT
  rm -rf "$TMPDIR_UPDATE"
  git diff --stat packages/opencode/package.nix 2>/dev/null || true
}

main "$@"
