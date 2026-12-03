#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
usage() { echo 'Usage: ictrek_build.sh build <amd64|arm64> <base|cuda12|cuda13|jetpack6> <vX.Y.Z_YYYYMMDD> <output-dir>'; echo '       ictrek_build.sh package <version> <component-dir> <output-dir> [amd64|arm64]'; }
validate_version() { [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+_[0-9]{8}$ ]] || { echo 'Expected vX.Y.Z_YYYYMMDD' >&2; exit 2; }; }
absolute_dir() { mkdir -p "$1"; (cd "$1" && pwd); }

case "${1:-}" in
build)
  [[ $# == 5 ]] || { usage; exit 2; }
  arch=$2; component=$3; version=$4; validate_version "$version"
  [[ "$arch" == amd64 || "$arch" == arm64 ]] || exit 2
  output=$(absolute_dir "$5")
  case "$component" in
    base) targets=(publish-llama-server-cpu publish-go);;
    cuda12) targets=(publish-llama-server-cuda_v12);;
    cuda13) targets=(publish-llama-server-cuda_v13);;
    jetpack6)
      [[ "$arch" == arm64 ]] || { echo 'JetPack requires arm64' >&2; exit 2; }
      targets=("publish-llama-server-cuda_${component}");;
    *) usage; exit 2;;
  esac
  # CPU/CUDA/JetPack do not need the upstream ROCm development image.
  # Retain the upstream targets, presets, dependency bundling and license generation.
  almalinux_image=${ICTREK_ALMALINUX_IMAGE:-almalinux:8}
  [[ "$almalinux_image" =~ ^[a-zA-Z0-9._:/-]+$ ]] || exit 2
  work=$(mktemp -d "${TMPDIR:-/tmp}/ictrek-ollama-build.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  sed -e "s|rocm/dev-almalinux-8:\${ROCMVERSION}-complete AS base-amd64|almalinux:8 AS base-amd64|" \
      -e "s| almalinux:8 AS base-| $almalinux_image AS base-|" \
      -e 's|RUN dnf install -y yum-utils ccache|RUN dnf install -y epel-release \&\& dnf install -y git yum-utils ccache|' \
      Dockerfile >"$work/Dockerfile"
  inputs=()
  if [[ -n "${ICTREK_NATIVE_BUILD_JOBS:-}" ]]; then
    [[ "$ICTREK_NATIVE_BUILD_JOBS" =~ ^[1-9][0-9]*$ ]] || exit 2
    sed -e "/^COPY cmake cmake$/a\\
ENV CMAKE_BUILD_PARALLEL_LEVEL=$ICTREK_NATIVE_BUILD_JOBS
" "$work/Dockerfile" >"$work/Dockerfile.jobs"
    mv "$work/Dockerfile.jobs" "$work/Dockerfile"
  fi
  if [[ -n "${ICTREK_LLAMA_CPP_SOURCE:-}" ]]; then
    llama_source=$(cd "$ICTREK_LLAMA_CPP_SOURCE" && pwd)
    test -f "$llama_source/CMakeLists.txt"
    # Build hosts receive the pinned source with the Ollama patches already applied.
    sed -e '/^COPY cmake cmake$/a\
COPY --from=ictrek-llama-cpp / /opt/ictrek/llama.cpp
' \
      -e 's|cmake -S llama/server --preset|cmake -S llama/server -DFETCHCONTENT_SOURCE_DIR_LLAMA_CPP=/opt/ictrek/llama.cpp -DOLLAMA_LLAMA_CPP_SKIP_COMPAT_PATCH=ON -DCMAKE_DISABLE_FIND_PACKAGE_Git=ON --preset|' \
      -e '/^RUN go mod download$/i\
ARG GOPROXY=https://proxy.golang.org\
ENV GOVCS=*:off
' \
      -e 's|go build -trimpath|go build -buildvcs=false -trimpath|' \
      "$work/Dockerfile" >"$work/Dockerfile.offline"
    mv "$work/Dockerfile.offline" "$work/Dockerfile"
    inputs+=(--build-context "ictrek-llama-cpp=$llama_source" --build-arg "GOPROXY=${GOPROXY:-https://proxy.golang.org}")
  fi
  if [[ -n "${ICTREK_BUILD_TOOLCHAIN:-}" ]]; then
    toolchain=$(cd "$ICTREK_BUILD_TOOLCHAIN" && pwd)
    [[ -x "$toolchain/cmake/bin/cmake" && -x "$toolchain/ninja" && -x "$toolchain/go/bin/go" ]]
    python3 - "$work/Dockerfile" <<'PYTOOLS'
from pathlib import Path
import re
import sys

dockerfile = Path(sys.argv[1])
text = dockerfile.read_text()
cmake = 'COPY --from=ictrek-toolchain /cmake/ /opt/ictrek/cmake/\nENV PATH=/opt/ictrek/cmake/bin:$PATH'
ninja = 'COPY --from=ictrek-toolchain /ninja /usr/local/bin/ninja'
go = 'COPY --from=ictrek-toolchain /go/ /usr/local/go/'
replacements = (
    (r'^RUN curl [^\n]*Kitware[^\n]*\n(?:.*\n)*?    && rm /tmp/cmake\.tar\.gz$', cmake, 1),
    (r'^RUN dnf install -y unzip [^\n]*\n(?:.*\n)*?    && rm /tmp/ninja\.zip$', ninja, 1),
    (r'^(RUN apt-get update && apt-get install -y curl ccache git unzip) [^\n]*\n(?:.*\n)*?    && rm /tmp/ninja\.zip$', r'\1' + '\n' + cmake + '\n' + ninja, 1),
    (r'^RUN curl [^\n]*golang\.org/dl/[^\n]*\n(?:.*\n)*?    && rm /tmp/go\.tar\.gz$', go, 2),
)
for pattern, replacement, expected in replacements:
    text, count = re.subn(pattern, replacement, text, flags=re.MULTILINE)
    if count != expected:
        raise SystemExit(f'Expected {expected} upstream toolchain downloads matching {pattern}, got {count}')
dockerfile.write_text(text)
PYTOOLS
    inputs+=(--build-context "ictrek-toolchain=$toolchain")
    if [[ "$component" == cuda12 || "$component" == cuda13 ]] && [[ -d "$toolchain/rpms/$component" ]]; then
      cuda_env="CUDA${component#cuda}VERSION"
      sed -E '/\\$/!s|^RUN (dnf install -y cuda-toolkit-.*'"$cuda_env"'.*)$|RUN --mount=type=bind,from=ictrek-toolchain,source=/rpms/'"$component"',target=/run/ictrek-rpms \1 /run/ictrek-rpms/*.rpm|' \
        "$work/Dockerfile" >"$work/Dockerfile.rpms"
      mv "$work/Dockerfile.rpms" "$work/Dockerfile"
    fi
  fi
  for target in "${targets[@]}"; do
    args=(--platform "linux/$arch" --file "$work/Dockerfile" --target "$target"
      --build-arg "GOFLAGS='-ldflags=-w -s -X=github.com/ollama/ollama/version.Version=${version#v} -X=github.com/ollama/ollama/server.mode=release'"
      --provenance=false --sbom=false --output "type=local,dest=$work/$target")
    if [[ "${ICTREK_BUILD_CACHE:-}" == gha ]]; then
      args+=(--cache-from "type=gha,scope=ollama-$arch-$component-$target" --cache-to "type=gha,scope=ollama-$arch-$component-$target,mode=max")
    fi
    docker buildx build "${args[@]}" "${inputs[@]}" .
    cp -a "$work/$target/." "$output/"
  done
  ;;
package)
  [[ $# == 4 || $# == 5 ]] || { usage; exit 2; }
  version=$2; validate_version "$version"
  components=$(absolute_dir "$3"); output=$(absolute_dir "$4")
  case "${5:-all}" in
    all) architectures=(amd64 arm64);;
    amd64|arm64) architectures=("$5");;
    *) usage; exit 2;;
  esac
  work=$(mktemp -d "${TMPDIR:-/tmp}/ictrek-ollama-package.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  archives=()
  for arch in "${architectures[@]}"; do
    root="$work/$arch"; mkdir -p "$root"
    selected_components=(base cuda13)
    if [[ "$arch" == amd64 ]]; then
      selected_components+=(cuda12)
    fi
    for component in "${selected_components[@]}"; do
      test -d "$components/$arch-$component/lib/ollama"
      cp -a "$components/$arch-$component/." "$root/"
    done
    test -x "$root/bin/ollama"
    test -x "$root/lib/ollama/llama-server"
    if [[ "$arch" == amd64 ]]; then
      test -f "$root/lib/ollama/cuda_v12/libggml-cuda.so"
    fi
    test -f "$root/lib/ollama/cuda_v13/libggml-cuda.so"
    # Current upstream CMake publication already deduplicates CUDA payloads.
    archive="ollama-linux-$arch.tar.zst"
    tar -C "$root" --owner=0 --group=0 -cf - bin lib | zstd -T0 -19 -o "$output/$archive"
    archives+=("$archive")
    if [[ "$arch" == arm64 ]]; then
      root="$components/arm64-jetpack6"
      test -f "$root/lib/ollama/cuda_jetpack6/libggml-cuda.so"
      archive=ollama-linux-arm64-jetpack6.tar.zst
      tar -C "$root" --owner=0 --group=0 -cf - lib | zstd -T0 -19 -o "$output/$archive"
      archives+=("$archive")
    fi
  done
  (cd "$output" && sha256sum "${archives[@]}" >sha256sum.txt)
  ;;
*) usage; exit 2;;
esac
