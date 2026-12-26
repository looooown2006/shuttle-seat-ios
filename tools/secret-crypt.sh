#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-}"
INPUT="${2:-}"
OUTPUT="${3:-}"
KEY_REF="${4:-$HOME/.config/age/key.txt}"

if ! command -v age >/dev/null 2>&1; then
  echo "ERROR: age CLI not found." >&2
  exit 1
fi

case "$MODE" in
  encrypt)
    if [[ -z "$INPUT" || -z "$OUTPUT" || -z "${4:-}" ]]; then
      echo "Usage: $0 encrypt <in_file> <out_file.age> <age1_public_key>" >&2
      exit 1
    fi
    age -r "$KEY_REF" -o "$OUTPUT" "$INPUT"
    ;;
  decrypt)
    if [[ -z "$INPUT" || -z "$OUTPUT" ]]; then
      echo "Usage: $0 decrypt <in_file.age> <out_file> [identity_path]" >&2
      exit 1
    fi
    age -d -i "$KEY_REF" -o "$OUTPUT" "$INPUT"
    ;;
  *)
    echo "Usage: $0 {encrypt|decrypt} ..." >&2
    exit 1
    ;;
esac
echo "$MODE succeeded: $OUTPUT"
