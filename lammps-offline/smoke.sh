#!/usr/bin/env bash
# Invoke inside an allocation after sourcing load-env.sh for this binary.
set -euo pipefail

has_cray_mpich() {
    local soname arrow library mpi_dir
    while read -r soname arrow library; do
        [[ $arrow == '=>' && $library == /* ]] || continue
        if [[ $soname =~ ^libmpi_(cray|gnu)(_[0-9]+)?\.so(\.[0-9]+)*$ ]]; then
            return 0
        fi

        # A generic libmpi name is shared by multiple MPI implementations.
        [[ $soname == libmpi.so || $soname == libmpi.so.* ]] || continue
        library=$(readlink -f -- "${library% \(0x*\)}") || continue
        [[ $library == /opt/cray/pe/mpich/* ]] && return 0
        for mpi_dir in "${MPICH_DIR:-}" "${CRAY_MPICH_DIR:-}" "${CRAY_MPICH_PREFIX:-}"; do
            [[ -n $mpi_dir ]] || continue
            mpi_dir=$(readlink -f -- "$mpi_dir") || continue
            [[ $library == "$mpi_dir"/* ]] && return 0
        done
    done
    return 1
}

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if (($# < 2)) || [[ $1 != cpu && $1 != gpu ]]; then
    echo 'Usage: smoke.sh cpu|gpu /absolute/path/to/lmp [srun flags ...]' >&2
    exit 2
fi
target=$1 binary=$2
shift 2
if [[ ! -x $binary ]]; then
    echo "LAMMPS executable unavailable: $binary" >&2
    exit 1
fi

output=${LAMMPS_SMOKE_OUTPUT:-}
temporary_output= audit_lib=
trap 'rm -f -- ${temporary_output:+"$temporary_output"} ${audit_lib:+"$audit_lib"}' EXIT
if [[ -z $output ]]; then
    output=$(mktemp "${TMPDIR:-/tmp}/lammps-smoke.XXXXXXXX")
    temporary_output=$output
fi
if ! linkage=$(LC_ALL=C ldd "$binary" 2>&1); then
    printf '%s\n' "$linkage" >&2
    echo 'Could not inspect LAMMPS shared libraries with ldd.' >&2
    exit 1
fi
printf '%s\n' "$linkage"
if [[ $linkage == *'=> not found'* ]]; then
    echo 'Unresolved LAMMPS shared libraries. See the "not found" entries above.' >&2
    exit 1
fi
if ! has_cray_mpich <<< "$linkage"; then
    echo 'No resolved HPE Cray MPICH library found. Check the MPI path above and the modules recorded in build-info.json.' >&2
    exit 1
fi

flags=(-var lj_style lj/cut) ranks=${SLURM_NTASKS:-2}
if [[ $target == gpu ]]; then
    ranks=${SLURM_NTASKS:-1}
    gpus=${GPUS_PER_NODE:-1}
    mpi_gpu=${MPICH_GPU_SUPPORT_ENABLED:-0}
    case "$mpi_gpu" in
        0) gpu_aware=off ;;
        1) gpu_aware=on ;;
        *) echo 'Set MPICH_GPU_SUPPORT_ENABLED to 0 or 1.' >&2; exit 2 ;;
    esac
    grep -q 'libmpi_gtl_cuda' <<< "$linkage" || { echo 'Cray CUDA GTL missing.' >&2; exit 1; }
    export MPICH_GPU_SUPPORT_ENABLED=$mpi_gpu
    flags=(-k on g "$gpus" -sf kk -pk kokkos gpu/aware "$gpu_aware"
           -var lj_style lj/cut/kk)
else
    export MPICH_GPU_SUPPORT_ENABLED=0
fi
application=("$binary")
if [[ ${LAMMPS_MPI_BUFFER_AUDIT:-0} == 1 ]]; then
    if [[ $target != gpu || $ranks != 2 || ${SLURM_JOB_NUM_NODES:-1} != 2 ]]; then
        echo 'The MPI buffer audit requires a GPU smoke job on two nodes with one MPI rank per node.' >&2
        exit 2
    fi
    nvcc=$(type -P nvcc) || { echo 'Load the CUDA toolkit to build the MPI buffer audit.' >&2; exit 1; }
    cuda_root=$(dirname -- "$(dirname -- "$nvcc")")
    cuda_lib="$cuda_root/lib64"
    [[ -e $cuda_lib/libcudart.so ]] || cuda_lib="$cuda_root/lib"
    # The shared run directory makes the audit library visible to both ranks.
    audit_lib=$(mktemp "$PWD/.lammps-mpi-buffer-audit.XXXXXXXX")
    cc -std=c11 -shared -fPIC -I"$cuda_root/include" -L"$cuda_lib" "-Wl,-rpath,$cuda_lib" \
        -o "$audit_lib" "$root/mpi-buffer-audit.c" -lcudart
    application=(env "LD_PRELOAD=$audit_lib${LD_PRELOAD:+:$LD_PRELOAD}" "$binary")
fi
launch=(srun --ntasks="$ranks" "$@" "${application[@]}" "${flags[@]}" -log none -in "$root/in.smoke")
printf 'Launching:'
printf ' %q' "${launch[@]}"
printf '\n'
"${launch[@]}" | tee "$output"
if [[ $(grep -c '^Loop time of ' "$output") != 1 ]]; then
    echo 'Expected one completed LAMMPS run. Check rank startup and the Slurm MPI plugin.' >&2
    exit 1
fi
if [[ $target == gpu ]]; then
    if ! grep -Fq 'GPU(s) per node' "$output" ||
        ! grep -Eq '^[[:space:]]*attributes:.*[ ,]kokkos_device([,[:space:]]|$)' "$output"; then
        echo 'LAMMPS did not report a Kokkos device neighbor list for the GPU smoke test.' >&2
        exit 1
    fi
    if ! grep -Fq "CPU use with $ranks MPI tasks x" "$output"; then
        echo "Expected $ranks MPI tasks in the LAMMPS run summary." >&2
        exit 1
    fi
    printf 'GPU smoke passed: Kokkos device neighbor list, %s GPU(s) requested per node, %s MPI tasks (gpu/aware setting: %s).\n' \
        "$gpus" "$ranks" "$gpu_aware"
fi

if [[ -n $audit_lib ]]; then
    if ! awk -F '[ =]+' -v aware="$gpu_aware" '
        /^GPU_MPI_AUDIT rank=[01] host=[^[:space:]]+ send=[0-9]+ recv=[0-9]+ device_send=[0-9]+ device_recv=[0-9]+$/ {
            nodes += !($5 in hosts)
            hosts[$5] = 1
            reports[$3]++
            if ($7 == 0 || $9 == 0 ||
                (aware == "on" && ($11 == 0 || $13 == 0)) ||
                (aware == "off" && ($11 != 0 || $13 != 0))) failed = 1
        }
        END { exit (failed || nodes != 2 || reports[0] != 1 || reports[1] != 1) }
    ' "$output"; then
        echo 'MPI buffer audit failed. Check the GPU_MPI_AUDIT rows for both hosts and their send/receive counts.' >&2
        exit 1
    fi
    if [[ $gpu_aware == on ]]; then
        echo 'MPI buffer audit passed: LAMMPS passed CUDA device buffers to MPI sends and receives on both nodes.'
    else
        echo 'MPI buffer audit passed: the host-staged control passed no CUDA device buffers to the audited MPI calls.'
    fi
fi
