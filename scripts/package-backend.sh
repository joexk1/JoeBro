#!/bin/sh
# Copy runtime modules only. Xcode's output list also enforces the sandbox.
set -eu
dest="$SCRIPT_OUTPUT_FILE_0"
mkdir -p "$dest"
case "$CONFIGURATION" in *-Personal) exit 0 ;; esac
mkdir -p "$dest/skills/joebro"
src="$SCRIPT_INPUT_FILE_0"
for f in "$src"/jb_*.py "$src"/joebro_backend.py "$src"/artifact_store.py; do
    case "$f" in */jb_profiles.py) continue ;; esac
    cp "$f" "$dest/"
done
cp "$SCRIPT_INPUT_FILE_1" "$dest/jb_profiles.py"
cp "$src/skills/joebro/SKILL.md" "$dest/skills/joebro/"
