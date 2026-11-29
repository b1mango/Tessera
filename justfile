set shell := ["bash", "-euo", "pipefail", "-c"]

build:
    cd core && cargo build --workspace
    TESSERA_CORE_LIB_DIR="$PWD/core/target/debug" && export TESSERA_CORE_LIB_DIR && cd mac && swift build

test:
    cd core && cargo fmt --all -- --check
    cd core && cargo clippy --workspace --all-targets -- -D warnings
    cd core && cargo build --workspace
    cd core && cargo test --workspace
    cd core && cargo run -p tessera-bench -- --smoke
    cd mac && TESSERA_CORE_LIB_DIR="$(cd ../core && pwd)/target/debug" swift test

bench *args:
    cd core && set -- {{args}}; if [ "$#" -eq 0 ]; then set -- --smoke; fi; cargo run --release -p tessera-bench -- "$@"

app:
    ./scripts/build-app.sh

cert:
    ./scripts/dev-cert.sh

fmt:
    cd core && cargo fmt --all
    if swift format --help >/dev/null 2>&1; then cd mac && swift format -i -r Sources Tests; else echo '未找到 swift format，跳过 Swift 格式化。'; fi
