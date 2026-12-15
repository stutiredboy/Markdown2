# Sourced by the inline and block benchmarks. Workloads and resources always
# belong to the checkout that owns the script, including for source comparisons.
benchmark_bundle() {
    local repo_root="$1" bin
    if ! bin="$(cd "$repo_root" && swift build -c debug --show-bin-path)"; then
        printf 'Could not query the SwiftPM Debug output path in %s. Run swift build -c debug first.\n' "$repo_root" >&2
        return 1
    fi
    if [ -z "$bin" ] || [ ! -d "$bin/MD2_MD2Core.bundle" ]; then
        printf 'Missing MD2_MD2Core.bundle in SwiftPM Debug output %s. Run swift build -c debug first.\n' "${bin:-<empty>}" >&2
        return 1
    fi
    printf '%s\n' "$bin/MD2_MD2Core.bundle"
}

write_benchmark_bundle_accessor() {
    cat > "$1" <<'ACCESSOR'
import Foundation

extension Bundle {
    static var module: Bundle {
        Bundle(path: ProcessInfo.processInfo.environment["MD2_BENCH_BUNDLE"]!)!
    }
}
ACCESSOR
}
