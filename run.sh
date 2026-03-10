#!/usr/bin/env bash
#
# run.sh — Compile and run JarCopyManager
#
# Usage:
#   ./run.sh                                              (uses hardcoded defaults)
#   ./run.sh --sources dir1,dir2,dir3 --dest outdir       (custom paths)
#   ./run.sh --help                                       (show usage)
#

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$SCRIPT_DIR/src"
OUT_DIR="$SCRIPT_DIR/out"

# Compile
echo "Compiling JarCopyManager..."
mkdir -p "$OUT_DIR"
javac -d "$OUT_DIR" "$SRC_DIR/JarCopyManager.java"
echo "Compilation successful."
echo ""

# Run — forward all CLI arguments
cd "$SCRIPT_DIR"
java -cp "$OUT_DIR" JarCopyManager "$@"
