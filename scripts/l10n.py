#!/usr/bin/env python3
"""Localization workflow helper for VPN Bypass.

Single source of truth: Sources/VPNBypassCore/Resources/languages.json

Subcommands:
    status                     Show translation coverage across all languages
    sync-plists                Sync CFBundleLocalizations in Info.plist & Proxy/Info.plist
    export <lang> [--missing]  Export keys as JSON (all or missing only) for translation
    import <lang> <file.json>  Merge translations from JSON into <lang>.lproj/Localizable.strings
    import-info <file.json>    Merge InfoPlist.strings (app + proxy) for one or all languages
    init <lang|all>            Scaffold missing .lproj directories
"""

import argparse
import json
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = ROOT / "Sources" / "VPNBypassCore" / "Resources"
PROXY = ROOT / "Proxy"
MANIFEST = RESOURCES / "languages.json"
INFO_PLISTS = [ROOT / "Info.plist", PROXY / "Info.plist"]

SPECIFIER = re.compile(r"%(\d+\$)?[-+ #0-9.]*((?:hh|h|ll|l|q|L)?[@dDiuUxXoOfeEgGcCsSp%])")
STRINGS_LINE = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";\s*$')


def load_manifest() -> dict:
    return json.loads(MANIFEST.read_text(encoding="utf-8"))


def unescape_strings(raw: str) -> str:
    out = []
    i = 0
    while i < len(raw):
        if raw[i] == "\\" and i + 1 < len(raw):
            nxt = raw[i + 1]
            if nxt == "n":
                out.append("\n")
            elif nxt == "r":
                out.append("\r")
            elif nxt == "t":
                out.append("\t")
            elif nxt == '"':
                out.append('"')
            elif nxt == "\\":
                out.append("\\")
            else:
                out.append("\\" + nxt)
            i += 2
        else:
            out.append(raw[i])
            i += 1
    return "".join(out)


def escape_strings(value: str) -> str:
    return (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )


def load_catalog(language: str, table: str = "Localizable", base: Path = RESOURCES) -> dict:
    path = base / f"{language}.lproj" / f"{table}.strings"
    if not path.exists():
        return {}
    result = subprocess.run(
        ["plutil", "-convert", "json", "-o", "-", str(path)],
        check=True, capture_output=True, text=True,
    )
    return json.loads(result.stdout)


def specifiers(text: str) -> list:
    found, implicit = [], 0
    for m in SPECIFIER.finditer(text):
        if m.group(2) == "%":
            continue
        if m.group(1):
            position = int(m.group(1)[:-1])
        else:
            implicit += 1
            position = implicit
        found.append(f"%{position}${m.group(2)}")
    return sorted(found)


def cmd_sync_plists(_args) -> int:
    manifest = load_manifest()
    codes = [lang["code"] for lang in manifest["languages"]]
    for plist_path in INFO_PLISTS:
        with plist_path.open("rb") as f:
            data = plistlib.load(f)
        data["CFBundleDevelopmentRegion"] = manifest["default"]
        data["CFBundleLocalizations"] = codes
        with plist_path.open("wb") as f:
            plistlib.dump(data, f, fmt=plistlib.FMT_XML, sort_keys=False)
        print(f"Synced {plist_path.relative_to(ROOT)} ({len(codes)} languages)")
    return 0


def cmd_status(_args) -> int:
    manifest = load_manifest()
    ref_code = manifest["default"]
    ref_keys = load_catalog(ref_code, "Localizable")
    ref_set = set(ref_keys)
    print(f"Reference ({ref_code}): {len(ref_set)} keys\n")
    print(f"{'Code':<10} {'Native Name':<22} {'Keys':>6} {'Missing':>8} {'Extra':>6} {'SpecErr':>8} {'AppIP':>6} {'PrxIP':>6}")
    print("-" * 80)
    for lang in manifest["languages"]:
        code = lang["code"]
        cat = load_catalog(code, "Localizable")
        missing = len(ref_set - set(cat))
        extra = len(set(cat) - ref_set)
        spec_err = sum(1 for k, v in cat.items() if k in ref_set and specifiers(k) != specifiers(v))
        app_ip = "ok" if (RESOURCES / f"{code}.lproj" / "InfoPlist.strings").exists() else "MISS"
        prx_ip = "ok" if (PROXY / f"{code}.lproj" / "InfoPlist.strings").exists() else "MISS"
        print(f"{code:<10} {lang['nativeName']:<22} {len(cat):>6} {missing:>8} {extra:>6} {spec_err:>8} {app_ip:>6} {prx_ip:>6}")
    return 0


def cmd_export(args) -> int:
    manifest = load_manifest()
    ref_code = manifest["default"]
    ref_path = RESOURCES / f"{ref_code}.lproj" / "Localizable.strings"
    existing = load_catalog(args.lang, "Localizable") if args.missing else {}

    ordered = {}
    for line in ref_path.read_text(encoding="utf-8").splitlines():
        m = STRINGS_LINE.match(line.strip())
        if not m:
            continue
        key = unescape_strings(m.group(1))
        if args.missing and key in existing:
            continue
        ordered[key] = existing.get(key, unescape_strings(m.group(2)))

    payload = json.dumps(ordered, ensure_ascii=False, indent=2) + "\n"
    if args.output:
        Path(args.output).write_text(payload, encoding="utf-8")
        print(f"Exported {len(ordered)} keys to {args.output}")
    else:
        sys.stdout.write(payload)
    return 0


def write_strings_preserving_layout(lang_code: str, native_name: str, translations: dict) -> Path:
    manifest = load_manifest()
    ref_path = RESOURCES / f"{manifest['default']}.lproj" / "Localizable.strings"
    target_dir = RESOURCES / f"{lang_code}.lproj"
    target_dir.mkdir(parents=True, exist_ok=True)
    target_path = target_dir / "Localizable.strings"

    out_lines = []
    first_line = True
    for raw_line in ref_path.read_text(encoding="utf-8").splitlines():
        if first_line:
            first_line = False
            out_lines.append(f"/* Localizable.strings — {native_name} */")
            continue
        m = STRINGS_LINE.match(raw_line.strip())
        if m:
            key = unescape_strings(m.group(1))
            val = translations.get(key, unescape_strings(m.group(2)))
            out_lines.append(f'"{escape_strings(key)}" = "{escape_strings(val)}";')
        else:
            out_lines.append(raw_line)

    target_path.write_text("\n".join(out_lines) + "\n", encoding="utf-8")
    # Validate syntax immediately with plutil
    subprocess.run(["plutil", "-lint", str(target_path)], check=True, capture_output=True, text=True)
    return target_path


def cmd_import(args) -> int:
    manifest = load_manifest()
    lang_entry = next((l for l in manifest["languages"] if l["code"] == args.lang), None)
    if not lang_entry:
        sys.exit(f"error: language {args.lang!r} not in {MANIFEST}")

    incoming = json.loads(Path(args.file).read_text(encoding="utf-8"))
    existing = load_catalog(args.lang, "Localizable")
    merged = dict(existing)
    merged.update(incoming)

    # Check specifiers before writing
    errors = []
    for k, v in incoming.items():
        if specifiers(k) != specifiers(v):
            errors.append(f"  {k!r}: expected {specifiers(k)}, got {specifiers(v)} in {v!r}")
    if errors:
        sys.exit("error: specifier mismatches:\n" + "\n".join(errors))

    path = write_strings_preserving_layout(args.lang, lang_entry["nativeName"], merged)
    print(f"Wrote {path.relative_to(ROOT)} ({len(merged)} keys, plutil OK)")
    return 0


def cmd_import_info(args) -> int:
    manifest = load_manifest()
    langs = {l["code"]: l["nativeName"] for l in manifest["languages"]}
    data = json.loads(Path(args.file).read_text(encoding="utf-8"))
    for code, entry in data.items():
        if code not in langs:
            sys.exit(f"error: language {code!r} not in {MANIFEST}")
        if "NSAppleEventsUsageDescription" in entry:
            p = RESOURCES / f"{code}.lproj" / "InfoPlist.strings"
            p.parent.mkdir(parents=True, exist_ok=True)
            val = escape_strings(entry["NSAppleEventsUsageDescription"])
            p.write_text(
                f'/* InfoPlist.strings — {langs[code]}. Shown by macOS in the Automation prompt. */\n'
                f'"NSAppleEventsUsageDescription" = "{val}";\n',
                encoding="utf-8",
            )
            subprocess.run(["plutil", "-lint", str(p)], check=True, capture_output=True, text=True)
        if "NSSystemExtensionUsageDescription" in entry:
            p = PROXY / f"{code}.lproj" / "InfoPlist.strings"
            p.parent.mkdir(parents=True, exist_ok=True)
            val = escape_strings(entry["NSSystemExtensionUsageDescription"])
            p.write_text(
                f'/* The approval alert macOS shows when per-app routing is turned on ({langs[code]}). */\n'
                f'"NSSystemExtensionUsageDescription" = "{val}";\n',
                encoding="utf-8",
            )
            subprocess.run(["plutil", "-lint", str(p)], check=True, capture_output=True, text=True)
        print(f"Updated InfoPlist.strings for {code}")
    return 0


def cmd_init(args) -> int:
    manifest = load_manifest()
    targets = [l["code"] for l in manifest["languages"]] if args.lang == "all" else [args.lang]
    for code in targets:
        (RESOURCES / f"{code}.lproj").mkdir(parents=True, exist_ok=True)
        (PROXY / f"{code}.lproj").mkdir(parents=True, exist_ok=True)
    print(f"Initialized .lproj directories for {len(targets)} language(s)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status", help="Show translation coverage across all languages")
    sub.add_parser("sync-plists", help="Sync CFBundleLocalizations in Info.plist & Proxy/Info.plist")

    p_exp = sub.add_parser("export", help="Export keys as JSON")
    p_exp.add_argument("lang")
    p_exp.add_argument("--missing", action="store_true")
    p_exp.add_argument("-o", "--output")

    p_imp = sub.add_parser("import", help="Merge translated JSON into Localizable.strings")
    p_imp.add_argument("lang")
    p_imp.add_argument("file")

    p_info = sub.add_parser("import-info", help="Write InfoPlist.strings for app & proxy from JSON")
    p_info.add_argument("file")

    p_init = sub.add_parser("init", help="Create missing .lproj directories")
    p_init.add_argument("lang")

    args = parser.parse_args()
    return {
        "status": cmd_status,
        "sync-plists": cmd_sync_plists,
        "export": cmd_export,
        "import": cmd_import,
        "import-info": cmd_import_info,
        "init": cmd_init,
    }[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
