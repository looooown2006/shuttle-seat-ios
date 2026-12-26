#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "Usage: IPA_ENC_PASS=<pass> $0 <input.ipa.enc> [output.ipa]" >&2
  exit 1
fi

IN_FILE="$1"
OUT_FILE="${2:-${IN_FILE%.enc}}"
if [ "$OUT_FILE" = "$IN_FILE" ]; then
  OUT_FILE="${IN_FILE}.ipa"
fi

if [ -z "${IPA_ENC_PASS:-}" ]; then
  read -r -s -p "IPA_ENC_PASS: " IPA_ENC_PASS
  echo ""
  export IPA_ENC_PASS
fi

openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
  -in "$IN_FILE" \
  -out "$OUT_FILE" \
  -pass env:IPA_ENC_PASS

echo "Decrypted -> $OUT_FILE"
