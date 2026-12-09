#!/usr/bin/env bash
# Fran: personal CPU/MPI LAMMPS build. Run on a connected build node.
# Use the site's GNU Cray PE and CMake 3.28+; set JOBS for your allocation.
set -eo pipefail

tag=stable_30Sep2026_update1
work=${WORK_ROOT:-"$HOME/lammps-ml-pace/$tag"}
prefix="$work/install"

if module is-loaded PrgEnv-cray; then module swap PrgEnv-cray PrgEnv-gnu; fi
module load PrgEnv-gnu cray-mpich libfabric xpmem
if module is-loaded craype-accel-nvidia90; then module unload craype-accel-nvidia90; fi
if [[ -n ${CMAKE_MODULE:-} ]]; then module load "$CMAKE_MODULE"; fi
module list

mkdir -p "$work"
if [[ ! -d $work/source/.git ]]; then
    git clone --depth 1 --branch "$tag" https://github.com/lammps/lammps.git "$work/source"
fi
[[ $(git -C "$work/source" describe --tags --exact-match HEAD) == "$tag" ]]

# Add more package names here as needed. CMake fetches the PACE dependency.
packages=()
for pkg in COLLOID KSPACE MANYBODY MC MOLECULE PHONON RIGID SHOCK MISC ML-PACE PLUGIN; do
    packages+=("-DPKG_$pkg=ON")
done
# Optional: PACE_ARCHIVE is the absolute path to the pinned dependency tarball.
extra=()
if [[ -n ${PACE_ARCHIVE:-} ]]; then extra+=("-DPACELIB_URL=file://$PACE_ARCHIVE"); fi

cc_path=$(command -v cc); cxx_path=$(command -v CC)
cmake -S "$work/source/cmake" -B "$work/build" \
    -DCMAKE_C_COMPILER="$cc_path" -DCMAKE_CXX_COMPILER="$cxx_path" -DMPI_CXX_COMPILER="$cxx_path" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=ON -DBUILD_MPI=ON -DFFT=KISS \
    -DPKG_KOKKOS=OFF -DPKG_GPU=OFF -DDOWNLOAD_POTENTIALS=OFF \
    -DCMAKE_DISABLE_FIND_PACKAGE_pace=ON "${packages[@]}" "${extra[@]}"
cmake --build "$work/build" --parallel "${JOBS:-4}"
cmake --install "$work/build"
printf 'Installed %s\n' "$prefix/bin/lmp"
# In a compute allocation with the same modules: srun -n 1 <prefix>/bin/lmp -h
