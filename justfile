# Recompile and launch Deadeye in production release mode.

set shell := ["bash", "-euo", "pipefail", "-c"]

export PATH := env("HOME") + "/.blood/bin:" + env("PATH")

maps := env("DEADEYE_MAPS", "")

# Recompile, package, and launch Deadeye.app in release mode
default: run

# Build the release binary (optimized + thin LTO)
build:
    blood check
    blood build --opt 3 --lto thin -o ./deadeye

# Package dist/Deadeye.app in release mode (optional: maps=/path/to/maps or DEADEYE_MAPS)
package maps=maps:
    @if [ -n "{{maps}}" ]; then \
        ./scripts/package.sh --maps "{{maps}}"; \
    else \
        ./scripts/package.sh; \
    fi

# Relaunch dist/Deadeye.app
launch:
    @if pkill -x Deadeye 2>/dev/null; then sleep 0.3; fi
    open dist/Deadeye.app

# Recompile, package, and launch dist/Deadeye.app
run maps=maps: (package maps) launch

# Run the test suite in release mode
test:
    blood test --release
