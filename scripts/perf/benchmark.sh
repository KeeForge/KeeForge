#!/usr/bin/env bash
# Builds the KDBX open/save benchmark in release and runs it. Arguments go to
# the benchmark; --help lists them. Build products go to the main checkout's
# scratch/perf-benchmark-build.
set -euo pipefail

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
main_checkout="$(git -C "$package_dir" worktree list --porcelain | sed -n '1s/^worktree //p')"
scratch="$main_checkout/scratch/perf-benchmark-build"

# -enable-testing lets the benchmark time KDBXKit's internal steps one by one.
build=(swift build -c release --package-path "$package_dir" --scratch-path "$scratch" -Xswiftc -enable-testing)
"${build[@]}" >&2
bin="$("${build[@]}" --show-bin-path)/kdbx-benchmark"

commit="$(git -C "$package_dir" rev-parse --short HEAD)"
git -C "$package_dir" diff --quiet HEAD -- || commit="$commit+dirty"
KDBX_BENCHMARK_COMMIT="$commit" exec "$bin" "$@"
