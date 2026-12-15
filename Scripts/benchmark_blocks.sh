#!/bin/bash
# Usage: Scripts/benchmark_blocks.sh [source-root] [output-dir]
# Compile the selected revision with -O and use this checkout's workloads.
# Run swift build once for resources. MD2_BENCH_SAMPLES/SIZES/WORKLOADS are optional.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
source_root="${1:-$repo_root}"
output_dir="${2:-$repo_root/.audit/block-benchmark}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
source "$repo_root/Scripts/benchmark_bundle.sh"
bundle="$(benchmark_bundle "$repo_root")"
write_benchmark_bundle_accessor "$output_dir/BundleAccessor.swift"
swiftc -O -package-name MD2 -target arm64-apple-macosx26.0 -o "$output_dir/block-probe" \
    "$source_root"/Sources/MD2Core/*.swift "$output_dir/BundleAccessor.swift" \
    "$repo_root/Tests/MD2CoreTests/BlockScalingWorkload.swift" \
    "$repo_root/Scripts/benchmark_blocks.swift"
MD2_BENCH_BUNDLE="$bundle" "$output_dir/block-probe" "$output_dir/fingerprints.json" | tee "$output_dir/timings.csv"
