#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Relocate Mach-O references from a Pixi prefix into a staged macOS app."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

THIN_MAGIC = {bytes.fromhex(value) for value in ("feedface", "cefaedfe", "feedfacf", "cffaedfe")}
FAT_MAGIC = {
    bytes.fromhex("cafebabe"): "big",
    bytes.fromhex("bebafeca"): "little",
    bytes.fromhex("cafebabf"): "big",
    bytes.fromhex("bfbafeca"): "little",
}
LOAD_COMMANDS = {
    "LC_LOAD_DYLIB",
    "LC_LOAD_WEAK_DYLIB",
    "LC_REEXPORT_DYLIB",
    "LC_LOAD_UPWARD_DYLIB",
    "LC_LAZY_LOAD_DYLIB",
}
PATH_COMMANDS = LOAD_COMMANDS | {"LC_RPATH", "LC_ID_DYLIB"}
ARCH_HEADER = re.compile(r" \(architecture ([^ )]+)\):$")


def macho_file(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    with path.open("rb") as binary:
        magic = binary.read(4)
        if magic in THIN_MAGIC:
            return True
        order = FAT_MAGIC.get(magic)
        # Reject Java class files, which start with the same 32-bit magic.
        return order is not None and 1 <= int.from_bytes(binary.read(4), order) <= 32


def load_paths(image: Path) -> dict[str, list[tuple[str, str]]]:
    output = subprocess.check_output(
        ["/usr/bin/otool", "-arch", "all", "-l", image], text=True
    )
    arch = ""
    command = ""
    slices: dict[str, list[tuple[str, str]]] = {}
    for line in output.splitlines():
        match = ARCH_HEADER.search(line)
        if match:
            arch = match[1]
            command = ""
            slices.setdefault(arch, [])
        field = line.strip()
        if field.startswith("cmd "):
            command = field[4:]
        elif command in PATH_COMMANDS and field.startswith(("name ", "path ")):
            value = field[5:].rsplit(" (offset ", 1)[0]
            slices.setdefault(arch, []).append((command, value))
            command = ""
    return slices


def original_suffix(value: str, prefixes: list[Path]) -> Path | None:
    if not value.startswith("/"):
        return None
    path = Path(os.path.normpath(value))
    for prefix in prefixes:
        if path.is_relative_to(prefix):
            return path.relative_to(prefix)
    return None


def relocation_args(
    image: Path, commands: list[tuple[str, str]], app: Path, prefixes: list[Path]
) -> list[str]:
    resources = app / "Contents" / "Resources"
    args = []
    rpaths = {os.path.normpath(value) for command, value in commands if command == "LC_RPATH"}
    for command, value in dict.fromkeys(commands):
        suffix = original_suffix(value, prefixes)
        if suffix is None:
            continue

        if command == "LC_ID_DYLIB":
            args.extend(("-id", "@rpath/" + os.path.relpath(image, resources / "lib")))
            continue

        target = resources / suffix
        # FreeCAD's packaging script relocates the QuickLook directory.
        if suffix.parts[:1] == ("Library",) and not target.exists():
            target = app / "Contents" / suffix
        if target.exists() and not target.resolve().is_relative_to(app):
            raise ValueError(f"{image}: packaged dependency escapes the app: {target}")

        relative = os.path.relpath(target, image.parent)
        replacement = "@loader_path" if relative == "." else "@loader_path/" + relative
        if command == "LC_RPATH":
            if not target.is_dir() or os.path.normpath(replacement) in rpaths:
                args.extend(("-delete_rpath", value))
            else:
                args.extend(("-rpath", value, replacement))
                rpaths.add(os.path.normpath(replacement))
        elif target.is_file():
            args.extend(("-change", value, replacement))
        else:
            raise ValueError(f"{image}: dependency {value} was not packaged at {target}")
    return args


def relocate(image: Path, app: Path, prefixes: list[Path]) -> bool:
    plans = {
        arch: relocation_args(image, commands, app, prefixes)
        for arch, commands in load_paths(image).items()
    }
    if not any(plans.values()):
        return False

    with tempfile.TemporaryDirectory(prefix=".ai-cad-relocate-", dir=image.parent) as work:
        workspace = Path(work)
        staged = workspace / image.name
        if len({tuple(args) for args in plans.values()}) == 1:
            shutil.copy2(image, staged)
            args = next(iter(plans.values()))
            subprocess.run(["/usr/bin/install_name_tool", *args, staged], check=True)
        else:
            slices = []
            for arch, args in plans.items():
                if not arch:
                    raise ValueError(f"{image}: missing a universal-binary architecture name")
                thin = workspace / f"slice-{arch}"
                subprocess.run(["/usr/bin/lipo", image, "-thin", arch, "-output", thin], check=True)
                if args:
                    subprocess.run(["/usr/bin/install_name_tool", *args, thin], check=True)
                slices.append(thin)
            subprocess.run(["/usr/bin/lipo", "-create", *slices, "-output", staged], check=True)
            shutil.copymode(image, staged)
        for commands in load_paths(staged).values():
            for _, value in commands:
                if original_suffix(value, prefixes) is not None:
                    raise ValueError(f"{image}: relocation left an original prefix reference: {value}")
        subprocess.run(
            ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", staged],
            check=True,
        )
        staged.replace(image)
    return True


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path, help="original Pixi environment prefix")
    parser.add_argument("app", type=Path, help="staged .app bundle")
    args = parser.parse_args()
    prefix = args.prefix.absolute()
    app = args.app.resolve()
    prefixes = sorted({prefix, prefix.resolve()}, key=lambda path: -len(path.parts))
    if app.suffix != ".app" or not (app / "Contents" / "Resources").is_dir():
        parser.error("expected a staged .app with Contents/Resources")
    if any(origin == Path("/") or app.is_relative_to(origin) for origin in prefixes):
        parser.error("the Pixi prefix must be separate from the staged app")
    try:
        count = sum(
            relocate(path, app, prefixes)
            for path in (app / "Contents").rglob("*")
            if macho_file(path)
        )
    except (OSError, subprocess.CalledProcessError, ValueError) as error:
        parser.exit(1, f"Ai-CAD relocation: {error}\n")
    print(f"Relocated Pixi paths in {count} Mach-O files.")


if __name__ == "__main__":
    main()
