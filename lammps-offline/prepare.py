#!/usr/bin/env python3
"""Prepare the LAMMPS scripts and a verified source archive for offline transfer."""

import argparse
import subprocess
import tarfile
import tempfile
from pathlib import Path

from sources import ROOT, download, import_archive, stage_pace, write_bundle


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", nargs="?", default="latest", help="latest or an upstream tag")
    parser.add_argument("--source", type=Path, help="local source archive (requires a release tag)")
    parser.add_argument("--sha256", help="expected SHA-256 for --source")
    parser.add_argument("--packages", type=Path, default=ROOT / "packages.cmake",
                        help="carry this CMake package file in the bundle")
    pace = parser.add_mutually_exclusive_group()
    pace.add_argument("--pace-archive", type=Path, help="local release-pinned PACE tarball")
    pace.add_argument("--skip-pace", action="store_true",
                      help="omit PACE for a custom package list or locally supplied dependency")
    parser.add_argument("--output", type=Path, default=Path("dist/lammps-offline.tar.gz"))
    args = parser.parse_args()
    if args.source and args.release == "latest":
        parser.error("--source requires an explicit release tag")
    if args.sha256 and not args.source:
        parser.error("--sha256 requires --source")

    with tempfile.TemporaryDirectory(prefix="lammps-source-") as directory:
        if args.source:
            archive, source = import_archive(args.source, args.release, args.sha256, Path(directory))
        else:
            archive, source = download(args.release, Path(directory))
        pace_archive = None
        if not args.skip_pace:
            pace_archive, source["pace"] = stage_pace(archive, Path(directory), args.pace_archive)
        write_bundle(args.output, archive, source, args.packages, pace_archive)
    print(f"Prepared {source['tag']}: {args.output} and {args.output}.sha256")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, tarfile.TarError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from None
