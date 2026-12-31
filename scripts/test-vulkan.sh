#!/bin/bash
# Strict native link and fake-dispatch tests. No Vulkan SDK or GPU required.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-vulkan.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
flags=(-std=c23 -Wall -Wextra -Werror -O1 -Inative/vulkan)
cc=${CC:-clang}

# Compile the actual Blood symbol list into the link check. A syntax-only
# compilation cannot detect a missing implementation or declaration.
grep -Eo '"deye_m3_[[:alnum:]_]+"' app/render3d.blood | tr -d '"' | sort -u > "$work/required"
test -s "$work/required"
{
    echo '#include "vk_types.h"'
    echo 'void (*volatile required[])(void) = {'
    awk '{print "    (void (*)(void))" $1 ","}' "$work/required"
    echo '}; int main(void) { return required[0] == NULL; }'
} > "$work/link.c"
"$cc" "${flags[@]}" "$work/link.c" native/vulkan/vk_{context,upload,passes}.c -lm -ldl -o "$work/link"
"$work/link"
echo "Linked $(awk 'END {print NR}' "$work/required") Blood renderer imports."
"$cc" "${flags[@]}" scripts/test-vulkan-upload.c native/vulkan/vk_{upload,passes}.c -lm -ldl -o "$work/test"
"$work/test"
