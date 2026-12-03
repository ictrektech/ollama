#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() { echo 'Usage: ictrek_release.sh check|status; ictrek_release.sh release vX.Y.Z_YYYYMMDD <package-dir>'; }
action=${1:-}
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)

case "$action" in
check)
  for script in scripts/ictrek_build.sh scripts/ictrek_release.sh scripts/build_image.sh scripts/feishu_release.sh; do
    bash -n "$script"
  done
  git diff --check
  ;;
release)
  [[ $# == 3 && "$2" =~ ^v[0-9]+\.[0-9]+\.[0-9]+_[0-9]{8}$ ]] || { usage; exit 2; }
  version=$2
  packages=$(cd "$3" && pwd)
  expected=(ollama-linux-amd64.tar.zst ollama-linux-arm64.tar.zst ollama-linux-arm64-jetpack6.tar.zst)
  assets=()
  for archive in "${expected[@]}" sha256sum.txt; do
    [[ -s "$packages/$archive" ]] || { echo "Missing release asset: $archive" >&2; exit 1; }
    assets+=("$packages/$archive")
  done
  diff -u <(printf '%s\n' "${expected[@]}" | sort) <(awk '{print $2}' "$packages/sha256sum.txt" | sort)
  (cd "$packages" && shasum -a 256 -c sha256sum.txt)

  [[ -z "$(git status --porcelain)" ]] || { echo 'Release requires a clean working tree' >&2; exit 1; }
  branch=$(git symbolic-ref --short HEAD)
  head=$(git rev-parse HEAD)
  [[ "$head" == "$(git ls-remote origin "refs/heads/$branch" | cut -f1)" ]] || { echo 'Local HEAD must be pushed' >&2; exit 1; }
  ref="refs/tags/$version"
  if ! git show-ref --verify --quiet "$ref"; then
    git tag -a "$version" -m "ictrek Ollama $version"
  fi
  [[ "$(git rev-parse "$ref^{commit}")" == "$head" ]] || { echo 'Local tag does not point to the release commit' >&2; exit 1; }
  git push origin "$ref"
  gh release create "$version" "${assets[@]}" --verify-tag --draft --title "$version" --generate-notes --repo "$repo"
  gh workflow run ictrek-release.yaml --ref "$version" -f "version=$version" --repo "$repo"
  ;;
status)
  gh run list --repo "$repo" --workflow ictrek-release.yaml --limit 5
  ;;
*)
  usage; exit 2
  ;;
esac
