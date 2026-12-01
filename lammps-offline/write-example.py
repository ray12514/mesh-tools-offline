#!/usr/bin/env python3
"""Generate a reusable user job after a successful LAMMPS smoke test."""

import grp
import json
import os
import re
import shlex
import shutil
import sys
import tempfile
from pathlib import Path

from install import install_modes, shared_directory
from sources import ROOT


def job_script(info, target, srun_flags):
    env = os.environ
    gpu = target == "gpu"
    nodes = int(env.get("SLURM_JOB_NUM_NODES", "1"))
    ranks = int(env.get("SLURM_NTASKS", "1" if gpu else "2"))
    gpus = int(env.get("GPUS_PER_NODE", "1")) if gpu else 0
    mpi_gpu = env.get("MPICH_GPU_SUPPORT_ENABLED", "0") if gpu else "0"
    module_path = Path(info["modulefile"])
    module_name = info.get("module_name", str(module_path.relative_to("modulefiles")))
    module_root = info.get("module_root", str(Path(info["prefix"]) / "modulefiles"))
    executable = Path(info["executable"]).name

    lines = ["#!/usr/bin/env bash", f"#SBATCH --job-name=lammps-{target}",
             "#SBATCH --time=00:05:00", f"#SBATCH --nodes={nodes}",
             f"#SBATCH --ntasks={ranks}"]
    tasks_per_node = env.get("SLURM_NTASKS_PER_NODE")
    if tasks_per_node:
        lines.append(f"#SBATCH --ntasks-per-node={int(tasks_per_node)}")
    if env.get("SLURM_CPUS_PER_TASK"):
        lines.append(f"#SBATCH --cpus-per-task={int(env['SLURM_CPUS_PER_TASK'])}")
    partition = env.get("SLURM_JOB_PARTITION")
    if partition:
        if not re.fullmatch(r"[A-Za-z0-9_,.+-]+", partition):
            raise ValueError("Unexpected Slurm partition name")
        lines.append(f"#SBATCH --partition={partition}")
    if gpu:
        gres = env.get("LAMMPS_EXAMPLE_GRES", f"gpu:{gpus}")
        if not re.fullmatch(r"gpu:(?:[A-Za-z0-9_.+-]+:)?[1-9][0-9]*", gres):
            raise ValueError("Use a GPU GRES such as gpu:h200:2 for LAMMPS_EXAMPLE_GRES")
        if int(gres.rsplit(":", 1)[1]) != gpus:
            raise ValueError("LAMMPS_EXAMPLE_GRES must match GPUS_PER_NODE")
        lines.append(f"#SBATCH --gres={gres}")

    lines.extend([
        "",
        f"# LAMMPS {info['tag']}; {info['compiler']}/{target}",
        "# Select your site's matching programming environment before submitting.",
        "# Required modules from this build:",
        *[f"#   {module}" for module in info["required_modules"]],
        "# Copy this directory to a writable work directory and cd into it.",
        "# Submit: sbatch -A YOUR_PROJECT run.sbatch [input-file]",
        "# Edit the partition, time, allocation, and matching srun/Kokkos options as needed.",
        "# The default input is the installation smoke test; supply your own for production.",
        "set -eo pipefail",
        f"module use {shlex.quote(module_root)}",
        f"module load {shlex.quote(module_name)}",
        "module list",
        f"if [[ $(command -v {shlex.quote(executable)}) != {shlex.quote(str(Path(info['prefix']) / info['executable']))} ]]; then",
        '    echo "LAMMPS module did not select the expected executable." >&2',
        "    exit 1",
        "fi",
        f"export MPICH_GPU_SUPPORT_ENABLED={mpi_gpu}",
        'input=${1:-in.smoke}',
        "",
    ])
    if gpu:
        lines.append("# Kokkos g is GPUs per node; use one MPI rank per GPU.")
    command = ["srun", f"--ntasks={ranks}", *srun_flags, executable]
    if gpu:
        command += ["-k", "on", "g", str(gpus), "-sf", "kk", "-pk", "kokkos",
                    "gpu/aware", "on" if mpi_gpu == "1" else "off"]
    lines.append(shlex.join(command) + ' -in "$input"')
    return "\n".join(lines) + "\n"


def main():
    target, binary, *srun_flags = sys.argv[1:]
    prefix = Path(binary).absolute().parent.parent
    receipt = prefix / "build-info.json"
    if not receipt.is_file():
        print(f"Skipped user example: no installation receipt at {receipt}")
        return
    info = json.loads(receipt.read_text())
    if info["target"] != target:
        raise ValueError(f"Target does not match {receipt}")
    default_root = Path(os.environ.get("SLURM_SUBMIT_DIR", os.getcwd())) / "lammps-examples"
    root = Path(os.environ.get("LAMMPS_EXAMPLE_DIR") or default_root).expanduser().resolve()
    group = info.get("group") if Path(info["prefix"]) in root.parents else None
    gid = grp.getgrnam(group).gr_gid if group else os.getegid()
    script = job_script(info, target, srun_flags)
    shared_directory(root, gid)
    job_id = os.environ.get("SLURM_JOB_ID", "manual")
    if not re.fullmatch(r"[A-Za-z0-9_-]+", job_id):
        raise ValueError("Unexpected Slurm job ID")
    output = Path(tempfile.mkdtemp(prefix=f"{target}-{job_id}-", dir=root))
    try:
        (output / "run.sbatch").write_text(script)
        style = "lj/cut/kk" if target == "gpu" else "lj/cut"
        (output / "in.smoke").write_text((ROOT / "in.smoke").read_text().replace("${lj_style}", style))
        install_modes(output, gid)
    except Exception:
        shutil.rmtree(output)
        raise
    print(f"User example written to {output}; copy this directory to a writable work area.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        raise SystemExit(str(error)) from None
