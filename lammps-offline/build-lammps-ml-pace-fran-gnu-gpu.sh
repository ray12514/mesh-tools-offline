#!/usr/bin/env bash
# Fran: standalone GNU/Cray MPICH + H200 Kokkos LAMMPS with ML-PACE.
# Run on an approved connected build node with the site's Cray PE; the site-default CMake module is loaded.
# JOBS=8 bash -l build-lammps-ml-pace-fran-gnu-gpu.sh
set -eo pipefail

tag=stable_30Sep2026_update1
work=${WORK_ROOT:-"$HOME/lammps-ml-pace/$tag/gnu-gpu"}
src="$work/source"
build="$work/build"
prefix="$work/install"

# Use the same programming environment as the standard Fran build.
type module >/dev/null 2>&1 || { echo 'Initialize environment modules (run with bash -l).' >&2; exit 1; }
printf 'Installing LAMMPS %s (GNU/H200 Kokkos) in %s\n' "$tag" "$prefix"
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
module load cmake
module list
cmake --version

cc_path=$(type -P cc) || { echo 'Cray cc wrapper missing.' >&2; exit 1; }
cxx_path=$(type -P CC) || { echo 'Cray CC wrapper missing.' >&2; exit 1; }
nvcc=$(type -P nvcc) || { echo 'nvcc missing; check CUDA_MODULE.' >&2; exit 1; }
host_cxx=$(type -P "${CUDA_HOST_CXX:-g++}") || { echo 'Select a CUDA-compatible GNU host compiler.' >&2; exit 1; }
"$cxx_path" --version
"$nvcc" --version
"$host_cxx" --version
export NVCC_WRAPPER_DEFAULT_COMPILER="$host_cxx"
mkdir -p "$build"
if [[ ! -d $src/.git ]]; then
    git clone --depth 1 --branch "$tag" https://github.com/lammps/lammps.git "$src"
fi
[[ $(git -C "$src" describe --tags --exact-match HEAD) == "$tag" ]] || { echo 'Source checkout does not match the release tag.' >&2; exit 1; }

# Standard Fran packages plus ML-PACE and PLUGIN. Add names to EXTRA_PACKAGES as needed.
package_names=(COLLOID KSPACE MANYBODY MC MOLECULE PHONON RIGID SHOCK MISC ML-PACE PLUGIN)
read -r -a additional <<< "${EXTRA_PACKAGES:-}"
packages=()
for pkg in "${package_names[@]}" "${additional[@]}"; do packages+=("-DPKG_$pkg=ON"); done

# Reproduce the Cray GPU link procedure. NVCC uses GNU to compile CUDA code;
# CC performs the final host link with the Cray CUDA-aware MPI libraries.
cat > "$build/cray-link.sh" <<'LINK'
#!/usr/bin/env bash
set -eu
driver=$1; shift
args=()
for arg in "$@"; do [[ $arg == -arch=sm_90 ]] || args+=("$arg"); done
exec "$driver" -dynamic --no-as-needed "${args[@]}"
LINK
cat > "$build/cray-cuda.cmake" <<'CMAKE'
if(CMAKE_VERSION VERSION_LESS 3.28 OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
  message(FATAL_ERROR "Use CMake 3.28+ and Cray CC with PrgEnv-gnu.")
endif()
function(fran_cuda_link)
  get_property(launcher GLOBAL PROPERTY RULE_LAUNCH_COMPILE)
  if(NOT launcher MATCHES "kokkos_launch_compiler")
    message(FATAL_ERROR "Expected Kokkos to compile CUDA through nvcc_wrapper.")
  endif()
  set(mpi_hints ${MPI_CXX_INCLUDE_DIRS})
  if(NOT "$ENV{MPICH_DIR}" STREQUAL "")
    list(PREPEND mpi_hints "$ENV{MPICH_DIR}/include")
  endif()
  find_path(cray_mpi_include NAMES mpi.h HINTS ${mpi_hints} NO_DEFAULT_PATH NO_CACHE REQUIRED)
  message(STATUS "Cray MPICH headers for nvcc: ${cray_mpi_include}")
  foreach(target IN ITEMS lammps lmp)
    target_compile_options(${target} BEFORE PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-I${cray_mpi_include}>")
  endforeach()
  find_package(CUDAToolkit REQUIRED)
  set_property(TARGET lmp PROPERTY RULE_LAUNCH_LINK "bash ${CMAKE_CURRENT_FUNCTION_LIST_DIR}/cray-link.sh")
  target_link_libraries(lmp PRIVATE CUDA::cudart)
endfunction()
cmake_language(DEFER CALL fran_cuda_link)
CMAKE

# PACE is downloaded by its upstream CMake recipe. If needed, set PACE_ARCHIVE
# to the absolute path of the matching upstream dependency archive.
extra=()
if [[ -n ${PACE_ARCHIVE:-} ]]; then extra+=("-DPACELIB_URL=file://$PACE_ARCHIVE"); fi
cmake -S "$src/cmake" -B "$build" -G 'Unix Makefiles' \
    -C "$src/cmake/presets/kokkos-cuda-nowrapper.cmake" \
    -DCMAKE_C_COMPILER="$cc_path" -DCMAKE_CXX_COMPILER="$cxx_path" -DMPI_CXX_COMPILER="$cxx_path" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=ON \
    -DBUILD_MPI=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_OMP=OFF -DLAMMPS_MACHINE=kokkos_cuda_cray \
    -DFFT=KISS -DFFT_KOKKOS=CUFFT -DPKG_KOKKOS=ON -DPKG_GPU=OFF \
    -DEXTERNAL_KOKKOS=OFF -DDOWNLOAD_KOKKOS=OFF -DDOWNLOAD_POTENTIALS=OFF \
    -DKokkos_ENABLE_CUDA=ON -DKokkos_ENABLE_SERIAL=ON -DKokkos_ENABLE_OPENMP=OFF \
    -DKokkos_ENABLE_HIP=OFF -DKokkos_ENABLE_SYCL=OFF \
    -DKokkos_ARCH_HOPPER90=ON -DKokkos_ARCH_NATIVE="${KOKKOS_ARCH_NATIVE:-ON}" \
    -DKokkos_ENABLE_CUDA_RELOCATABLE_DEVICE_CODE=OFF -DKokkos_ENABLE_COMPILE_AS_CMAKE_LANGUAGE=OFF \
    -DKokkos_COMPILE_LAUNCHER="$src/lib/kokkos/bin/kokkos_launch_compiler" \
    -DKokkos_NVCC_WRAPPER="$src/lib/kokkos/bin/nvcc_wrapper" \
    -DCUDAToolkit_ROOT="$(dirname "$(dirname "$nvcc")")" \
    -DCMAKE_PROJECT_lammps_INCLUDE="$build/cray-cuda.cmake" \
    -DCMAKE_DISABLE_FIND_PACKAGE_pace=ON "${packages[@]}" "${extra[@]}"
cmake --build "$build" --parallel "${JOBS:-4}"
cmake --install "$build"
printf 'Installed %s\n' "$prefix/bin/lmp_kokkos_cuda_cray"
# On a compute allocation, load the same modules and run the installed
# lmp_kokkos_cuda_cray -h to check ML-PACE, PLUGIN, KOKKOS and pace/kk.
# For a run using both H200s per node, request two MPI ranks and two GPUs
# per node with Slurm. Set MPICH_GPU_SUPPORT_ENABLED=1 and use:
# srun --ntasks-per-node=2 --gpu-bind=none <binary> -k on g 2 -sf kk -pk kokkos newton on neigh half gpu/aware on -in in.lammps
# Use pair_style pace product with a suitable ACE potential and input file.
