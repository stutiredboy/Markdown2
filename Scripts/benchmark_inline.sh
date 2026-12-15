#!/bin/bash
# Usage: Scripts/benchmark_inline.sh [source-root] [output-dir]
# Builds a `swiftc -O` probe of the inline renderer and renders the scaling
# workloads InlineRenderingPerformanceTests uses. To measure another revision,
# extract it with `git archive <revision> Sources | tar -x -C <dir>` and pass
# that directory; the workloads always come from this checkout, so both runs
# render the same documents. Run `swift build` once first for the resource
# bundle. MD2_BENCH_SAMPLES sets the samples per size (default 5).
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
source_root="${1:-$repo_root}"
output_dir="${2:-$repo_root/.audit/inline-benchmark}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
source "$repo_root/Scripts/benchmark_bundle.sh"
bundle="$(benchmark_bundle "$repo_root")"
write_benchmark_bundle_accessor "$output_dir/BundleAccessor.swift"
swiftc -O -package-name MD2 -target arm64-apple-macosx26.0 -o "$output_dir/inline-probe" \
    "$source_root"/Sources/MD2Core/*.swift "$output_dir/BundleAccessor.swift" \
    "$repo_root/Tests/MD2CoreTests/InlineScalingWorkload.swift" \
    "$repo_root/Scripts/benchmark_inline.swift"
MD2_BENCH_BUNDLE="$bundle" "$output_dir/inline-probe" | tee "$output_dir/inline.md"
