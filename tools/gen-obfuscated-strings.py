#!/usr/bin/env python3
"""Generate Sources/Auth/ObfuscatedStrings.swift from an auth base URL."""

from __future__ import annotations

import argparse
import os
import secrets
from pathlib import Path


def format_bytes(data: list[int]) -> str:
    lines = []
    for i in range(0, len(data), 8):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + 8])
        lines.append(f"        {chunk}")
    return ",\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--app-id", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--seed", default=os.environ.get("OBF_SEED", ""))
    args = parser.parse_args()

    url = args.url.strip().rstrip("/")
    if not url.startswith("https://"):
        raise SystemExit("ERROR: --url must start with https://")

    if args.seed:
        import hashlib
        key = list(hashlib.sha256(args.seed.encode("utf-8")).digest()[:12])
    else:
        key = list(secrets.token_bytes(12))

    raw = list(url.encode("utf-8"))
    encoded = [b ^ key[i % len(key)] for i, b in enumerate(raw)]

    swift = f"""import Foundation

enum ObfuscatedStrings {{
    private static let key: [UInt8] = [
{format_bytes(key)}
    ]

    private static let authBaseBytes: [UInt8] = [
{format_bytes(encoded)}
    ]

    static let appId = "{args.app_id}"

    static var authBaseURL: String {{
        decode(authBaseBytes, key: key)
    }}

    static func decode(_ bytes: [UInt8], key: [UInt8]) -> String {{
        guard !key.isEmpty else {{ return "" }}
        let plain = bytes.enumerated().map {{ index, byte in
            byte ^ key[index % key.count]
        }}
        return String(bytes: plain, encoding: .utf8) ?? ""
    }}

    static func encode(_ plain: String, key: [UInt8]) -> [UInt8] {{
        guard !key.isEmpty else {{ return [] }}
        return Array(plain.utf8).enumerated().map {{ index, byte in
            byte ^ key[index % key.count]
        }}
    }}
}}
"""
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(swift, encoding="utf-8")
    print(f"Wrote {out} ({len(encoded)} encoded bytes)")


if __name__ == "__main__":
    main()
