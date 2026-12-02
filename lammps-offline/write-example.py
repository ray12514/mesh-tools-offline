#!/usr/bin/env python3
"""Generate a standalone LAMMPS job from an installed build receipt."""

import argparse
import grp
import json
import os
import re
import shlex
import shutil
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

from install import install_modes, shared_directory
from sources import ROOT, release_tag


DEFAULT_SYSTEM = "FRAN"


@dataclass
class Layout:
    nodes: int
    ranks: int
    tasks_per_node: Optional[int] = None
    cpus_per_task: Optional[int] = None
    partition: Optional[str] = None
    gres: Optional[str] = None
    kokkos_gpus: Optional[int] = None
    gpu_aware: str = "0"
    physical_cores: bool = False


def sample_stem(info, system):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]*", system):
        raise ValueError("Use letters, numbers, hyphens, or underscores for the system label")
    version = release_tag(info["tag"]).split("_", 1)[1]
    return f"LAMMPS_{version}_{info['target'].upper()}_{system.upper()}"


def job_script(info, layout, srun_flags, filename):
    target = info["target"]
    gpu = target == "gpu"
    module_name = info.get("module_name") or str(Path(info["modulefile"]).relative_to("modulefiles"))
    executable = Path(info["executable"]).name

    lines = ["#!/bin/bash -l", f"#SBATCH --job-name=lammps-{target}",
             "#SBATCH --account=YOUR_PROJECT",
             "#SBATCH --time=00:05:00", f"#SBATCH --nodes={layout.nodes}",
             f"#SBATCH --ntasks={layout.ranks}", "#SBATCH --exclusive"]
    if layout.tasks_per_node:
        lines.append(f"#SBATCH --ntasks-per-node={layout.tasks_per_node}")
    if layout.cpus_per_task:
        lines.append(f"#SBATCH --cpus-per-task={layout.cpus_per_task}")
    if layout.physical_cores:
        lines.append("#SBATCH --threads-per-core=1")
    if layout.partition:
        if not re.fullmatch(r"[A-Za-z0-9_,.+-]+", layout.partition):
            raise ValueError("Unexpected Slurm partition name")
        lines.append(f"#SBATCH --partition={layout.partition}")
    if gpu:
        if not re.fullmatch(r"gpu:(?:[A-Za-z0-9_.+-]+:)?[1-9][0-9]*", layout.gres or ""):
            raise ValueError("Use a GPU GRES such as gpu:h200:2")
        reserved = int(layout.gres.rsplit(":", 1)[1])
        gpus = min(2, reserved) if layout.kokkos_gpus is None else layout.kokkos_gpus
        if not 1 <= gpus <= reserved:
            raise ValueError(f"Kokkos GPUs per node must be between 1 and the {reserved} GPUs reserved by GRES")
        if layout.gpu_aware not in ("0", "1"):
            raise ValueError("Set MPICH_GPU_SUPPORT_ENABLED to 0 or 1")
        lines.append(f"#SBATCH --gres={layout.gres}")

    lines.extend([
        "",
        f"# Submit from this directory with sbatch -A YOUR_PROJECT {filename} [input-file].",
        "set -e  # Stop if module setup fails.",
        "",
    ])
    if info["compiler"] == "gnu":
        lines.extend(["# Start from Fran's default Cray environment and switch to GNU.",
                      "module swap PrgEnv-cray PrgEnv-gnu"])
    else:
        lines.append("# Use Fran's default PrgEnv-cray for this build.")
    if gpu:
        cuda = next((name for name in info["required_modules"]
                     if name.partition("/")[0] in ("cuda", "cudatoolkit")), "cuda/12.9")
        lines.extend(["# Select the Hopper accelerator environment for the H200.",
                      f"module load craype-accel-nvidia90 {shlex.quote(cuda)}"])
    private_modules = Path(info["prefix"]) / "modulefiles"
    if Path(info.get("module_root", private_modules)) == private_modules:
        lines.append(f"module use {shlex.quote(str(private_modules))}")
    lines.extend([f"module load {shlex.quote(module_name)}", ""])
    if layout.physical_cores:
        lines.append("export OMP_NUM_THREADS=1  # One thread per MPI rank.")
    if gpu:
        lines.append(f"export MPICH_GPU_SUPPORT_ENABLED={layout.gpu_aware}  # Allow GPU buffers in MPI when set to 1.")
    else:
        lines.append("export MPICH_GPU_SUPPORT_ENABLED=0  # Use host buffers for the CPU build.")
    if layout.nodes > 1:
        lines.append("export MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0  # Check for matching NIC counts.")
    lines.append("")
    lines.append("# Use the included in.smoke or pass an input file as the first job argument.")
    command = ["srun", *srun_flags, executable]
    if gpu:
        lines.append(f"# {executable} is LAMMPS Kokkos. The g value selects GPUs used per node.")
        aware = "on" if layout.gpu_aware == "1" else "off"
        kokkos = ["-k", "on", "g", str(gpus), "-sf", "kk",
                  "-pk", "kokkos", "gpu/aware", aware]
        lines.extend([shlex.join(command) + " \\", "    " + shlex.join(kokkos) + ' -in "${1:-in.smoke}"'])
    else:
        lines.append(f"# {executable} is the CPU LAMMPS executable.")
        lines.append(shlex.join(command) + ' -in "${1:-in.smoke}"')
    return "\n".join(lines) + "\n"


def publish(info, stem, script, default_root, job_id, samples_dir=None):
    target = info["target"]
    root = Path(samples_dir or os.environ.get("LAMMPS_EXAMPLE_DIR") or default_root).expanduser().resolve()
    if not re.fullmatch(r"[A-Za-z0-9_-]+", job_id):
        raise ValueError("Unexpected Slurm job ID")
    if samples_dir is not None:
        owner = next(path for path in (root, *root.parents) if path.is_dir())
        gid = owner.stat().st_gid
    else:
        group = info.get("group") if Path(info["prefix"]).resolve() in root.parents else None
        gid = grp.getgrnam(group).gr_gid if group else os.getegid()

    style = "lj/cut/kk" if target == "gpu" else "lj/cut"
    files = {f"{stem}.sbatch": script,
             "in.smoke": (ROOT / "in.smoke").read_text().replace("${lj_style}", style)}
    destination = root / stem if samples_dir is not None else None
    if destination is not None and (destination.exists() or destination.is_symlink()):
        if destination.is_dir() and not destination.is_symlink() and all(
                (destination / name).is_file() and (destination / name).read_text() == content
                for name, content in files.items()):
            print(f"User example already published at {destination}.")
            return
        raise ValueError(f"Sample already exists with different contents: {destination}. Choose another samples directory.")

    shared_directory(root, gid)
    prefix = f".{stem}-" if destination is not None else f"{target}-{job_id}-"
    output = Path(tempfile.mkdtemp(prefix=prefix, dir=root))
    try:
        for name, content in files.items():
            (output / name).write_text(content)
        install_modes(output, gid)
        if destination is not None:
            output.rename(destination)
    except Exception:
        shutil.rmtree(output)
        raise
    print(f"User example written to {destination or output}; copy this directory to a writable work area.")


def example_receipts(location):
    if not location.strip():
        raise ValueError("The installation path is empty. Set the prefix variable or pass the full install path.")

    path = Path(location).expanduser().absolute()
    if path.is_file() and path.parent.name == "bin":
        path = path.parent
    receipt = path if path.name == "build-info.json" else path / "build-info.json"
    if receipt.is_file():
        return [receipt.resolve()], False
    if path.name == "bin":
        receipt = path.parent / "build-info.json"
        if receipt.is_file():
            return [receipt.resolve()], False

    variants = sorted({child.resolve() for child in path.glob("*/build-info.json") if child.is_file()})
    if variants:
        return variants, True
    raise ValueError(f"No build-info.json found at {receipt}. Pass the installed release or variant directory.")


def generate_only(argv):
    parser = argparse.ArgumentParser(description="Create named Slurm scripts and in.smoke from installed LAMMPS builds.")
    parser.add_argument("--generate-only", action="store_true", help="write files without submitting a job")
    parser.add_argument("installation", help="shared release directory, installed variant directory, or executable")
    parser.add_argument("--partition", help="Slurm partition for the generated example")
    parser.add_argument("--cpu-partition", help="Slurm partition for the CPU example")
    parser.add_argument("--gpu-partition", help="Slurm partition for the GPU example")
    parser.add_argument("--samples-dir", help="shared directory for named sample folders")
    parser.add_argument("--system", default=DEFAULT_SYSTEM, help="system label in the example name (default: FRAN)")
    parser.add_argument("--gres", help="GPUs reserved per node for the GPU example (default: gpu:2)")
    parser.add_argument("--kokkos-gpus-per-node", type=int,
                        help="GPUs Kokkos uses per node (default: 2, or 1 with a one-GPU reservation)")
    args = parser.parse_args(argv)
    if args.samples_dir is not None and not args.samples_dir.strip():
        parser.error("--samples-dir needs the path to the shared samples directory")

    receipts, from_release_dir = example_receipts(args.installation)
    installs = {}
    for receipt in receipts:
        info = json.loads(receipt.read_text())
        target = info.get("target")
        if target not in ("cpu", "gpu"):
            raise ValueError(f"Expected a CPU or GPU installation receipt at {receipt}")
        if target in installs:
            other = installs[target][0]
            raise ValueError(f"Found multiple {target.upper()} variants. Pass one installed variant directory:\n"
                             f"  {other.parent}\n  {receipt.parent}")
        installs[target] = (receipt, info)
    if "gpu" not in installs and (args.gres is not None or args.kokkos_gpus_per_node is not None):
        parser.error("--gres and --kokkos-gpus-per-node require a GPU build")

    jobs = []
    for target, (receipt, info) in installs.items():
        if target == "gpu":
            layout = Layout(nodes=2, ranks=4, tasks_per_node=2,
                            partition=args.gpu_partition or args.partition or "YOUR_GPU_PARTITION",
                            gres=args.gres or os.environ.get("LAMMPS_EXAMPLE_GRES") or "gpu:2",
                            kokkos_gpus=args.kokkos_gpus_per_node, gpu_aware="1")
            flags = ["--kill-on-bad-exit=1", "--gpu-bind=none"]
        else:
            layout = Layout(nodes=1, ranks=192, tasks_per_node=192, cpus_per_task=1, physical_cores=True,
                            partition=args.cpu_partition or args.partition or "YOUR_CPU_PARTITION")
            flags = ["--kill-on-bad-exit=1", "--cpu-bind=cores"]
        root = receipt.parent / "examples" if from_release_dir else Path.cwd() / "lammps-examples"
        stem = sample_stem(info, args.system)
        jobs.append((info, stem, job_script(info, layout, flags, f"{stem}.sbatch"), root))
    for info, stem, script, root in jobs:
        publish(info, stem, script, root, "manual", samples_dir=args.samples_dir)


def main(argv):
    if argv[:1] in (["--generate-only"], ["-h"], ["--help"]):
        generate_only(argv)
        return

    target, binary, *srun_flags = argv
    receipt = Path(binary).absolute().parent.parent / "build-info.json"
    if not receipt.is_file():
        print(f"Skipped user example: no installation receipt at {receipt}")
        return
    info = json.loads(receipt.read_text())
    if info["target"] != target:
        raise ValueError(f"Target does not match {receipt}")

    env = os.environ
    gpu = target == "gpu"
    gpus = int(env.get("GPUS_PER_NODE", "1")) if gpu else 0
    ranks = int(env.get("SLURM_NTASKS", "1" if gpu else "2"))
    layout = Layout(nodes=int(env.get("SLURM_JOB_NUM_NODES", "1")), ranks=ranks,
                    tasks_per_node=int(env.get("SLURM_NTASKS_PER_NODE") or 0),
                    cpus_per_task=int(env.get("SLURM_CPUS_PER_TASK") or 0),
                    partition=env.get("SLURM_JOB_PARTITION"),
                    gres=env.get("LAMMPS_EXAMPLE_GRES", f"gpu:{gpus}") if gpu else None,
                    kokkos_gpus=gpus, gpu_aware=env.get("MPICH_GPU_SUPPORT_ENABLED", "0") if gpu else "0")
    default_root = Path(env.get("SLURM_SUBMIT_DIR", os.getcwd())) / "lammps-examples"
    stem = sample_stem(info, DEFAULT_SYSTEM)
    script = job_script(info, layout, [f"--ntasks={ranks}", *srun_flags], f"{stem}.sbatch")
    publish(info, stem, script, default_root, env.get("SLURM_JOB_ID", "manual"))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError) as error:
        raise SystemExit(str(error)) from None
