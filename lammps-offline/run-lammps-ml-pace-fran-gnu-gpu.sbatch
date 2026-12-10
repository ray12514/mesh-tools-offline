#!/bin/bash -l
#SBATCH --job-name=lammps-pace-h200
#SBATCH --nodes=2
#SBATCH --ntasks-per-node=2
#SBATCH --gres=gpu:2
#SBATCH --cpus-per-task=1
#SBATCH --exclusive
#SBATCH --time=00:30:00
#SBATCH --output=lammps-pace-%j.out

# Submit with your Fran project and H200 partition:
# sbatch -A YOUR_PROJECT -p YOUR_H200_PARTITION run-lammps-ml-pace-fran-gnu-gpu.sbatch in.lammps
# If needed, override --gres with Fran's typed GPU resource, keeping 2 GPUs/node.
set -eo pipefail

# Match the environment used by the standalone GPU installer.
IFS=: read -r -a loaded_modules <<< "${LOADEDMODULES:-}"
for loaded in "${loaded_modules[@]}"; do
    case "$loaded" in
        PrgEnv-*)
            [[ ${loaded%%/*} == PrgEnv-gnu ]] || module swap "$loaded" PrgEnv-gnu
            ;;
        craype-accel-*)
            [[ ${loaded%%/*} == craype-accel-nvidia90 ]] || module unload "$loaded"
            ;;
    esac
done
module load PrgEnv-gnu "${CRAY_MPI_MODULE:-cray-mpich}"
read -r -a site_modules <<< "${CRAY_EXTRA_MODULES-libfabric xpmem}"
if ((${#site_modules[@]})); then module load "${site_modules[@]}"; fi
module load "${CUDA_MODULE:-cuda/12.9}" craype-accel-nvidia90
module list

tag=stable_30Sep2026_update1
work=${WORK_ROOT:-"$HOME/lammps-ml-pace/$tag/gnu-gpu"}
lmp=${LAMMPS_BIN:-"$work/install/bin/lmp_kokkos_cuda_cray"}

# Stay in the submission directory so relative potential/data paths work.
cd "${SLURM_SUBMIT_DIR:?Submit this script with sbatch}"
input=${1:-in.lammps}
[[ -x $lmp ]] || { echo "Missing LAMMPS executable: $lmp" >&2; exit 1; }
[[ -f $input ]] || { echo "Missing input file: $input" >&2; exit 1; }

# One MPI rank per H200. Kokkos selects GPUs by local rank; keep both visible.
nodes=${SLURM_JOB_NUM_NODES:?Missing Slurm node count}
ranks=$((2 * nodes))
export OMP_NUM_THREADS=1
export MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0
export MPICH_GPU_SUPPORT_ENABLED=${MPICH_GPU_SUPPORT_ENABLED:-1}
case "$MPICH_GPU_SUPPORT_ENABLED" in
    1) aware=on ;;
    0) aware=off ;;
    *) echo 'MPICH_GPU_SUPPORT_ENABLED must be 0 or 1.' >&2; exit 1 ;;
esac

printf 'LAMMPS: %s\nInput: %s\nNodes: %s; MPI ranks: %s; GPUs per node: 2\n' "$lmp" "$input" "$nodes" "$ranks"
srun --nodes="$nodes" --ntasks="$ranks" --ntasks-per-node=2 \
    --gpu-bind=none --kill-on-bad-exit=1 \
    "$lmp" -k on g 2 -sf kk -pk kokkos gpu/aware "$aware" -in "$input"
