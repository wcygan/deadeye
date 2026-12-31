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

# Check renderer shaders, uploads and recovery on a Metal device
test-metal:
    @scripts/test-metal.sh

# Check integrity, interrupted writes, recovery and upgrades in disposable libraries
recovery demo:
    @bash scripts/test-foundations.sh recovery {{quote(demo)}}

# Repeat replay controls in one process and check for sustained growth
soak demo cycles="12":
    @bash scripts/test-foundations.sh soak {{quote(demo)}} {{quote(cycles)}}

# Compare a candidate with an independent reference and exercise recovery and replay
foundations corpus demo baseline:
    @bash scripts/test-foundations.sh foundations {{quote(corpus)}} {{quote(demo)}} {{quote(baseline)}}
