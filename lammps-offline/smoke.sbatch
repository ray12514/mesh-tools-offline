#!/usr/bin/env bash
#SBATCH --job-name=lammps-smoke
#SBATCH --time=00:05:00
#SBATCH --nodes=1
set -eo pipefail

submit_dir=${SLURM_SUBMIT_DIR:-$PWD}
run_root=${LAMMPS_RUN_ROOT:-$submit_dir}
[[ $run_root == /* ]] || run_root=$submit_dir/$run_root
mkdir -p -- "$run_root"
run_root=$(cd -- "$run_root" && pwd -P)

job_id=${SLURM_JOB_ID:-manual-$$}
restart_count=${SLURM_RESTART_COUNT:-0}
run_dir=$run_root/lammps-smoke-$job_id
if [[ $restart_count != 0 ]]; then
    run_dir+=-restart-$restart_count
fi

# Slurm opens its output before the batch script runs, so leave a pointer there.
mkdir -- "$run_dir"
printf 'LAMMPS smoke output: %s\n' "$run_dir/batch.log"
exec > "$run_dir/batch.log" 2>&1
printf 'Slurm job ID: %s\nRun directory: %s\n' "$job_id" "$run_dir"

if (($# < 3)); then
    echo 'Usage: sbatch [allocation flags] smoke.sbatch gnu|cray cpu|gpu /absolute/path/to/lmp [srun flags ...]' >&2
    exit 2
fi
root=$(cd -- "${LAMMPS_REPO:-$submit_dir}" && pwd -P)
lane=$1 target=$2 binary=$3
shift 3
[[ $binary == /* ]] || binary=$PWD/$binary
# shellcheck source=load-env.sh
source "$root/load-env.sh" "$lane" "$target" "$run_dir/runtime-modules.txt" smoke
(
    cd -- "$run_dir"
    LAMMPS_SMOKE_OUTPUT="$run_dir/lammps.out" bash "$root/smoke.sh" "$target" "$binary" "$@"
)
LAMMPS_EXAMPLE_DIR="${LAMMPS_EXAMPLE_DIR:-$run_dir/examples}" \
    LAMMPS_EXAMPLE_MODULES_FILE="$run_dir/runtime-modules.txt" \
    python3 "$root/write-example.py" "$target" "$binary" "$@"
