#!/bin/bash
# Build a self-contained, ad-hoc-signed macOS bundle for local use.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.blood/bin:$PATH"
if [[ "$(uname -s)" != Darwin ]]; then
  echo "This bundle requires macOS." >&2
  exit 2
fi
maps=
rebuild=1
while (( $# )); do
  case "$1" in
    --maps) maps="${2:?Choose a local map-art folder}"; shift 2 ;;
    --no-build) rebuild=0; shift ;;
    *) echo "Usage: scripts/package.sh [--maps DIR] [--no-build]" >&2; exit 2 ;;
  esac
done
if [[ -n "$maps" && ! -d "$maps" ]]; then
  echo "The chosen maps directory does not exist." >&2
  exit 2
fi
if (( rebuild )); then
  blood check
  blood build --opt 3 --lto thin -o ./deadeye
fi
test -x ./deadeye
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/.package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Deadeye.app"
resources="$bundle/Contents/Resources"
icons="$stage/Deadeye.iconset"
mkdir -p "$bundle/Contents/MacOS" "$resources" "$icons"
install -m 755 ./deadeye "$bundle/Contents/MacOS/Deadeye"
install -m 644 native/Info.plist "$bundle/Contents/Info.plist"
install -m 644 assets/deadeye.png "$resources/deadeye.png"
if xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  # Opportunistically precompile Metal 3 shaders when Xcode MetalToolchain is installed.
  if python3 - "$stage" <<'PYEOF'
import pathlib, re, sys
stage = pathlib.Path(sys.argv[1])
def extract_chunks(header_path, array_name):
    text = pathlib.Path(header_path).read_text(encoding="utf-8")
    m = re.search(rf'kM3Shader{array_name}Chunks\[\]\s*=\s*\{{(.*?)\n\}};', text, re.S)
    if not m:
        raise RuntimeError(f"missing {array_name} chunks")
    body = m.group(1)
    parts = []
    for lm in re.finditer(r'"((?:[^"\\]|\\.)*)"', body):
        parts.append(lm.group(1).encode("utf-8").decode("unicode_escape"))
    return "".join(parts)
common = extract_chunks("native/metal/m3_shaders_common.h", "Common")
world = extract_chunks("native/metal/m3_shaders_world.h", "World")
fx = extract_chunks("native/metal/m3_shaders_fx.h", "Fx")
post = extract_chunks("native/metal/m3_shaders_post.h", "Post")
(stage / "m3_world.metal").write_text(common + world, encoding="utf-8")
(stage / "m3_fx.metal").write_text(fx, encoding="utf-8")
(stage / "m3_post.metal").write_text(post, encoding="utf-8")
PYEOF
  then
    xcrun -sdk macosx metal -std=metal3.0 -ffast-math -c "$stage/m3_world.metal" -o "$stage/m3_world.air"
    xcrun -sdk macosx metal -std=metal3.0 -ffast-math -c "$stage/m3_fx.metal" -o "$stage/m3_fx.air"
    xcrun -sdk macosx metal -std=metal3.0 -ffast-math -c "$stage/m3_post.metal" -o "$stage/m3_post.air"
    xcrun -sdk macosx metallib "$stage/m3_world.air" "$stage/m3_fx.air" "$stage/m3_post.air" -o "$resources/deadeye-m3.metallib"
    echo "Bundled precompiled deadeye-m3.metallib."
  fi
fi
./deadeye --icon "$stage/master.png"
for pts in 16 32 128 256 512; do
  sips -z "$pts" "$pts" "$stage/master.png" --out "$icons/icon_${pts}x${pts}.png" >/dev/null
  size=$((2 * pts))
  sips -z "$size" "$size" "$stage/master.png" --out "$icons/icon_${pts}x${pts}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$resources/Deadeye.icns"
if [[ -n "$maps" ]]; then
  # Only explicitly requested, local artwork. No demos, geometry or links.
  copied=0
  for manifest in "$maps"/*/manifest.json; do
    [[ -f "$manifest" && ! -L "$manifest" ]] || continue
    src=$(dirname "$manifest")
    map=$(basename "$src")
    [[ "$map" =~ ^[A-Za-z0-9_-]+$ && ! -L "$src" ]] || continue
    [[ -f "$src/radar_upper.webp" && ! -L "$src/radar_upper.webp" ]] || continue
    out="$resources/maps/$map"
    mkdir -p "$out"
    for name in manifest.json radar_upper.webp radar_lower.webp badge.webp banner.webp; do
      if [[ -f "$src/$name" && ! -L "$src/$name" ]]; then
        install -m 644 "$src/$name" "$out/$name"
      fi
    done
    copied=$((copied + 1))
  done
  if (( ! copied )); then echo "No supported map artwork found." >&2; exit 2; fi
  echo "Included $copied local map folders for personal use."
fi
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --deep --strict "$bundle"
dest="$PWD/dist/Deadeye.app"
if [[ -e "$dest" ]]; then
  if [[ -L "$dest" || "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")" != com.wcygan.deadeye ]]; then
    echo "Refusing to replace an unrelated bundle." >&2
    exit 1
  fi
  mv "$dest" "$stage/previous.app"
fi
if ! mv "$bundle" "$dest"; then
  if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest"; fi
  exit 1
fi
echo "$dest"
