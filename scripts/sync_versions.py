#!/usr/bin/env python3
"""Single Source of Truth version synchronizer & drift checker for SolunarDesk.

Reads `versions.toml` at the repository root and synchronizes (or checks):
  - App & packaging metadata:
      flutter/pubspec.yaml
      flutter/lib/solunar/state/app_state.dart
      .github/workflows/flutter-build.yml
  - Rust crates:
      Cargo.toml (upstream base version check)
      crates/solunar-hwcodec/Cargo.toml
      crates/solunar-hwcodec/src/vram/control.rs (solunar-phase)
      crates/solunar-pulse/Cargo.toml
      crates/solunar-protocol/Cargo.toml
      crates/solunar-transport/Cargo.toml
      crates/solunar-net-plugin/Cargo.toml
      crates/solunar-net-rustdesk/Cargo.toml
      crates/solunar-server/Cargo.toml
      libs/scrap/Cargo.toml
      libs/hbb_common/Cargo.toml
  - Dart modules:
      flutter/lib/solunar/canvas/canvas_topology.dart
  - Drivers:
      drivers/solunar_vdd/build.ps1
      drivers/solunar_vdd/SolunarVDD/SolunarVDD.inf
  - Documentation:
      README.md (release/Pulse badges + Core Engines & Complete Module Directory tables)
      crates/solunar-hwcodec/README.md (header version)
      crates/solunar-pulse/README.md (header version)
      crates/solunar-phase/README.md (header version)
      flutter/lib/solunar/canvas/README.md (header version)
      drivers/solunar_vdd/README.md (header version)

Usage:
  python3 scripts/sync_versions.py          # apply versions.toml across the repo
  python3 scripts/sync_versions.py --check  # exit 1 if any file has drifted
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = REPO_ROOT / "versions.toml"


def parse_simple_toml(path: Path) -> Dict[str, Dict[str, str]]:
    """Minimal zero-dependency TOML parser for flat [section] key = value tables."""
    try:
        import tomllib  # Python 3.11+

        raw = tomllib.loads(path.read_text(encoding="utf-8"))
        return {
            sec: {k: str(v) for k, v in vals.items()}
            for sec, vals in raw.items()
            if isinstance(vals, dict)
        }
    except ModuleNotFoundError:
        pass

    data: Dict[str, Dict[str, str]] = {}
    section = ""
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.split("#", 1)[0].strip()
        if not s:
            continue
        if s.startswith("[") and s.endswith("]"):
            section = s[1:-1].strip()
            data.setdefault(section, {})
            continue
        if "=" in s and section:
            k, v = s.split("=", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            data[section][k] = v
    return data


def replace_regex(
    rel_path: str,
    pattern: str,
    replacement: str,
    *,
    count: int = 1,
    flags: int = re.MULTILINE,
    changes: List[Tuple[str, str]],
    check_only: bool,
) -> bool:
    path = REPO_ROOT / rel_path
    if not path.exists():
        changes.append((rel_path, "MISSING FILE"))
        return False
    original = path.read_text(encoding="utf-8")
    updated, n = re.subn(pattern, replacement, original, count=count, flags=flags)
    if n == 0:
        changes.append((rel_path, f"PATTERN NOT FOUND: {pattern}"))
        return False
    if updated != original:
        changes.append((rel_path, f"updated ({pattern})"))
        if not check_only:
            path.write_text(updated, encoding="utf-8")
        return True
    return False


def sync_cargo_version(
    rel_path: str,
    version: str,
    *,
    changes: List[Tuple[str, str]],
    check_only: bool,
) -> bool:
    return replace_regex(
        rel_path,
        r'(^\[package\][\s\S]*?^version\s*=\s*")[^"]+(")',
        rf"\g<1>{version}\g<2>",
        changes=changes,
        check_only=check_only,
    )


def sync_readme_module_row(
    label_prefix: str,
    version_cell: str,
    *,
    changes: List[Tuple[str, str]],
    check_only: bool,
) -> bool:
    escaped = re.escape(label_prefix)
    pattern = rf"(^\| \*\*{escaped}\*\*[^|\n]*\|[^|\n]*\| )[^|\n]+( \|)"
    return replace_regex(
        "README.md",
        pattern,
        rf"\g<1>{version_cell}\g<2>",
        changes=changes,
        check_only=check_only,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync or check SolunarDesk versions.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Do not modify files; exit non-zero if any file drifts from versions.toml.",
    )
    parser.add_argument(
        "--no-cargo-lock",
        action="store_true",
        help="Skip refreshing Cargo.lock after updating Cargo.toml versions.",
    )
    args = parser.parse_args()

    if not MANIFEST_PATH.exists():
        print(f"ERROR: {MANIFEST_PATH} not found", file=sys.stderr)
        return 1

    cfg = parse_simple_toml(MANIFEST_PATH)
    app = cfg["app"]
    mods = cfg["modules"]

    app_ver = app["version"]
    build_num = app["build_number"]
    base_ver = app["rustdesk_base"]

    changes: List[Tuple[str, str]] = []
    cargo_changed = False

    # 1. App & packaging metadata
    replace_regex(
        "flutter/pubspec.yaml",
        r"^(version:\s*)[^\s#]+",
        rf"\g<1>{app_ver}+{build_num}",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "flutter/lib/solunar/state/app_state.dart",
        r"(static const String _fallbackAppVersion = ')[^']+(';)",
        rf"\g<1>{app_ver}\g<2>",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        ".github/workflows/flutter-build.yml",
        r'(^  APP_VERSION:\s*")[^"]+(")',
        rf"\g<1>{app_ver}\g<2>",
        changes=changes,
        check_only=args.check,
    )

    # 2. Rust crates
    cargo_targets = [
        ("Cargo.toml", base_ver),
        ("crates/solunar-hwcodec/Cargo.toml", mods["solunar_hwcodec"]),
        ("crates/solunar-phase/Cargo.toml", mods["solunar_phase"]),
        ("crates/solunar-pulse/Cargo.toml", mods["solunar_pulse"]),
        ("crates/solunar-protocol/Cargo.toml", mods["solunar_protocol"]),
        ("crates/solunar-transport/Cargo.toml", mods["solunar_transport"]),
        ("crates/solunar-net-plugin/Cargo.toml", mods["solunar_net_plugin"]),
        ("crates/solunar-net-rustdesk/Cargo.toml", mods["solunar_net_rustdesk"]),
        ("crates/solunar-server/Cargo.toml", mods["solunar_server"]),
        ("libs/scrap/Cargo.toml", mods["scrap"]),

        ("libs/hbb_common/Cargo.toml", mods["hbb_common"]),
    ]
    for rel, ver in cargo_targets:
        if sync_cargo_version(rel, ver, changes=changes, check_only=args.check):
            cargo_changed = True

    # 3. Embedded Rust & Dart module version constants
    replace_regex(
        "crates/solunar-hwcodec/src/vram/control.rs",
        r'(pub const SOLUNAR_PHASE_VERSION: &str = ")[^"]+(";)',
        rf'\g<1>{mods["solunar_phase"]}\g<2>',
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "flutter/lib/solunar/canvas/canvas_topology.dart",
        r"(const String kSolunarCanvasVersion = ')[^']+(';)",
        rf"\g<1>{mods['solunar_canvas']}\g<2>",
        changes=changes,
        check_only=args.check,
    )

    # 4. Windows Virtual Display Driver (SolunarVDD)
    replace_regex(
        "drivers/solunar_vdd/build.ps1",
        r'(\[string\]\$Version\s*=\s*")[^"]+(")',
        rf'\g<1>{mods["solunar_vdd"]}\g<2>',
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "drivers/solunar_vdd/SolunarVDD/SolunarVDD.inf",
        r"(^DriverVer=[0-9/]+,)[^\s]+",
        rf"\g<1>{mods['solunar_vdd']}",
        changes=changes,
        check_only=args.check,
    )

    # 5. README.md release/Pulse badges, Core Engines table & Complete Module Directory
    replace_regex(
        "README.md",
        r"(release-v)[0-9]+\.[0-9]+\.[0-9]+(-6B7CFF\?style=flat-square\" alt=\"Release v)[0-9]+\.[0-9]+\.[0-9]+(\")",
        rf"\g<1>{app_ver}\g<2>{app_ver}\g<3>",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "README.md",
        r"(transport-Solunar%20Pulse%20v)[0-9]+\.[0-9]+\.[0-9]+(%20\(SLNP\)-10B981\?style=flat-square\" alt=\"Solunar Pulse v)[0-9]+\.[0-9]+\.[0-9]+( SLNP\")",
        rf"\g<1>{mods['solunar_pulse']}\g<2>{mods['solunar_pulse']}\g<3>",
        changes=changes,
        check_only=args.check,
    )
    core_engine_rows = [
        ("solunar-hwcodec", f"`v{mods['solunar_hwcodec']}`"),
        ("solunar-phase", f"`v{mods['solunar_phase']}`"),
        ("solunar-pulse", f"`v{mods['solunar_pulse']}`<br/>*(SLNP v2.0)*"),
        ("SolunarCanvas", f"`v{mods['solunar_canvas']}`"),
        ("SolunarVDD", f"`v{mods['solunar_vdd']}`"),
    ]
    for mod_code, ver_cell in core_engine_rows:
        escaped = re.escape(mod_code)
        replace_regex(
            "README.md",
            rf"(^\| [^|\n]*<br/>`{escaped}` \| )[^|\n]+( \|)",
            rf"\g<1>{ver_cell}\g<2>",
            changes=changes,
            check_only=args.check,
        )
    readme_rows = [
        ("SolunarDesk Client", f"`{app_ver}` *(base `{base_ver}`)*"),
        ("solunar-hwcodec", f"`{mods['solunar_hwcodec']}`"),
        ("solunar-phase", f"`{mods['solunar_phase']}`"),
        ("scrap", f"`{mods['scrap']}`"),
        ("SolunarCanvas", f"`{mods['solunar_canvas']}`"),
        ("solunar-pulse", f"`{mods['solunar_pulse']}`"),
        ("solunar-protocol", f"`{mods['solunar_protocol']}`"),
        ("solunar-transport", f"`{mods['solunar_transport']}`"),
        ("hbb_common", f"`{mods['hbb_common']}`"),
        ("SolunarVDD", f"`{mods['solunar_vdd']}`"),
        ("solunar-net-plugin", f"`{mods['solunar_net_plugin']}`"),
        ("solunar-net-rustdesk", f"`{mods['solunar_net_rustdesk']}`"),
        ("solunar-server", f"`{mods['solunar_server']}`"),
    ]
    for label, cell in readme_rows:
        sync_readme_module_row(label, cell, changes=changes, check_only=args.check)

    # 6. Independent module README headers
    replace_regex(
        "crates/solunar-hwcodec/README.md",
        r"^(# `?solunar-hwcodec`? \(`hwcodec` v)[0-9]+\.[0-9]+\.[0-9]+(\))",
        rf"\g<1>{mods['solunar_hwcodec']}\g<2>",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "crates/solunar-pulse/README.md",
        r"^(# Solunar Pulse \(`solunar-pulse` v)[0-9]+\.[0-9]+\.[0-9]+( / SLNP v2\.0\))",
        rf"\g<1>{mods['solunar_pulse']}\g<2>",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "crates/solunar-phase/README.md",
        r"^(# Solunar-Phase 2\.0 \(`solunar-phase` v)[0-9]+\.[0-9]+\.[0-9]+(\))",
        rf"\g<1>{mods['solunar_phase']}\g<2>",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "flutter/lib/solunar/canvas/README.md",
        r"^(# `solunar-canvas` \(`SolunarCanvas` v)[0-9]+\.[0-9]+\.[0-9]+(\))",
        rf"\g<1>{mods['solunar_canvas']}\g<2>",
        changes=changes,
        check_only=args.check,
    )
    replace_regex(
        "drivers/solunar_vdd/README.md",
        r"^(# `SolunarVDD` \(`v)[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(`\))",
        rf"\g<1>{mods['solunar_vdd']}\g<2>",
        changes=changes,
        check_only=args.check,
    )

    if args.check:
        if changes:
            print("Version drift detected against versions.toml:", file=sys.stderr)
            for rel, reason in changes:
                print(f"  - {rel}: {reason}", file=sys.stderr)
            print("\nRun `python3 scripts/sync_versions.py` to fix.", file=sys.stderr)
            return 1
        print(
            f"OK: all versions aligned with versions.toml "
            f"(app={app_ver}+{build_num}, hwcodec={mods['solunar_hwcodec']}, "
            f"phase={mods['solunar_phase']}, pulse={mods['solunar_pulse']}, "
            f"transport={mods['solunar_transport']}, server={mods['solunar_server']}, "
            f"scrap={mods['scrap']}, canvas={mods['solunar_canvas']})"
        )
        return 0

    if changes:
        print("Synchronized versions from versions.toml:")
        for rel, reason in changes:
            print(f"  - {rel}: {reason}")
    else:
        print("All files already up to date with versions.toml.")

    if cargo_changed and not args.no_cargo_lock:
        cmd = [
            "cargo",
            "update",
            "--offline",
            "-p",
            "hwcodec",
            "-p",
            "solunar-phase",
            "-p",
            "scrap",
            "-p",
            "hbb_common",
            "-p",
            "solunar-pulse",
            "-p",
            "solunar-protocol",
            "-p",
            "solunar-transport",
            "-p",
            "solunar-net-plugin",
            "-p",
            "solunar-net-rustdesk",
            "-p",
            "solunar-server",
        ]
        subprocess.run(cmd, cwd=REPO_ROOT, check=False)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
