# LAMMPS on Cray with CMake

Build LAMMPS with `cc` and `CC`, Cray MPICH, and a separate install prefix for each compiler and target.

| Target | Default executable | FFT and acceleration |
| --- | --- | --- |
| Generic CPU | `bin/lmp` | MPI with KISS FFT (Kokkos disabled) |
| NVIDIA H200 | `bin/lmp_kokkos_cuda_cray` | KISS FFT for regular styles, cuFFT for Kokkos, and bundled Kokkos targeting `HOPPER90` |

Both targets enable `COLLOID`, `KSPACE`, `MANYBODY`, `MC`, `MOLECULE`, `PHONON`, `RIGID`, `SHOCK`, `MISC`, `ML-PACE`, and `PLUGIN`. The CPU build uses `pace`; the GPU build also provides `pace/kk` through Kokkos. PLUGIN enables loading ABI-compatible dynamic styles at runtime. [PACE styles](https://docs.lammps.org/pair_pace.html) · [Plugin command](https://docs.lammps.org/plugin.html) Pass `--machine NAME` to set the LAMMPS binary suffix for an existing site naming convention.

The setup resolves the latest stable release when connected, or uses a pinned archive that you stage ahead of time. On November 19, 2026, the latest stable release was `stable_30Sep2026_update1`. [LAMMPS release](https://github.com/lammps/lammps/releases/tag/stable_30Sep2026_update1)

## Set the site paths and modules

Use Bash on a target Linux build node with Cray PE, CMake 3.28 or newer, GNU Make, and Python 3.12 or a patched Python that provides `tarfile.data_filter`. Source downloads use `curl`. Keep the build directory on scratch for both the home and shared installs. Paths for the checkout, prefix and build directory should have no spaces or shell punctuation.

```bash
export BUILD_ROOT=/path/to/scratch/lammps
export CUDA_MODULE=cuda/12.9
# export CMAKE_MODULE=cmake/<site-version>
```

Check the CUDA module label on the target. `load-env.sh` selects `PrgEnv-gnu` or `PrgEnv-cray`, loads `cray-mpich`, and loads CUDA and `craype-accel-nvidia90` for GPU builds. It defaults to `libfabric xpmem` for the site module names. Use `CRAY_EXTRA_MODULES=''` if the site already supplies those dependencies. Set `PRGENV_MODULE`, `CRAY_MPI_MODULE` or `ACCEL_MODULE` to pin specific module names or versions for a given build. [HPE Cray MPI](https://cpe.ext.hpe.com/docs/25.09/mpt/mpich/intro_mpi.html)

CPU C++ compilation and linkage use the selected Cray wrapper and its compiler. GPU builds use the upstream Kokkos launcher to compile CUDA-capable C++ with `nvcc` and a compatible `g++`. The final link goes through the selected Cray `CC` wrapper so it can add the Cray CUDA GTL. For a GPU build with `PrgEnv-cray`, load a compatible GNU host compiler if needed and set `CUDA_HOST_CXX` to its `g++`. Match that compiler's C++ runtime to the site CCE stack. The GPU build uses the Kokkos Serial host backend with OpenMP off. It defaults to `Kokkos_ARCH_NATIVE=ON`, so build on a node with the same CPU architecture as the H200 nodes, or set `KOKKOS_ARCH_NATIVE=OFF` when building on a different node type. [LAMMPS Kokkos build options](https://docs.lammps.org/Build_extras.html#kokkos) · [CUDA host compiler support](https://docs.nvidia.com/cuda/archive/12.9.2/cuda-installation-guide-linux/index.html#host-compiler-support-policy)

The GPU build passes the loaded Cray MPICH include directory to `nvcc` because the Kokkos launcher bypasses `CC` when compiling CUDA. Look for `Cray MPICH headers for nvcc` in `build.log`. On sites that expose the path through `MPICH_DIR`, the header is at `$MPICH_DIR/include/mpi.h`. [HPCMP CUDA and MPI build guidance](https://centers.hpc.mil/users/docs/advancedTopics/Build_CUDA_src_with_MPI_when_mpih_not_found.html)

## Stage the offline source bundle

From a connected machine, prepare the transfer bundle. Use `latest` or a specific tag. For an archive already downloaded, pass its tag and `--source /path/to/source.tar.gz`. Add `--sha256` with the upstream digest when available. The bundle includes the LAMMPS archive, the PACE evaluator archive pinned by that release, and their SHA-256 hashes in the manifest. Pass `--pace-archive /path/to/libpace.tar.gz` if you already downloaded the exact upstream dependency. For custom package lists without ML-PACE, or builds with an explicitly supplied compatible local PACE library, use `--skip-pace`. Older releases without a recognized upstream SHA-256 pin require the local dependency route.

```bash
python3 prepare.py stable_30Sep2026_update1
```

Transfer `dist/lammps-offline.tar.gz` and `dist/lammps-offline.tar.gz.sha256` together. On the build node, verify the outer checksum and extract into a fresh directory. The bundle extracts to `lammps-offline/` for either `latest` or a pinned tag. The installer verifies the inner archive before using it. Set `--prefix` to choose the installation directory for each variant.

```bash
sha256sum -c lammps-offline.tar.gz.sha256 && tar -xzf lammps-offline.tar.gz
cd lammps-offline
```

If the tarball is already on the build node, you can also use `install.py --offline --source /path/to/source.tar.gz --release TAG --pace-archive /path/to/libpace.tar.gz` with the same compiler, target and prefix flags. Omit `--pace-archive` only if ML-PACE is disabled or a compatible local PACE dependency is supplied through your package configuration. The installer verifies the PACE archive against the selected source release and stages it in CMake’s build directory; no network access is needed. Keep the same source archive for the home and shared builds.

## Rehearse the build in your home directory

Set `tag` to the release you staged. If you prepared `latest`, use the resolved tag in `sources/source.json`. Adjust the [package settings](#select-packages) and site modules first, then build both GNU variants. Set `compiler=cray` and repeat if you plan to deploy the Cray variants.

```bash
tag=stable_30Sep2026_update1
compiler=gnu
test_root="$HOME/lammps-test/$tag"
smoke_root="$test_root"

for target in cpu gpu; do
  python3 install.py --offline --release "$tag" \
    --compiler "$compiler" --target "$target" \
    --prefix "$test_root/$compiler-$target" \
    --module-root "$test_root/modulefiles" \
    --build-root "$BUILD_ROOT" --jobs 8 || break
done
```

Each build keeps a `build.log` and `obj/CMakeCache.txt` in the scratch directory printed at startup. The installed `build-info.json` records the source and package-file hashes (and the verified PACE archive pin for staged offline builds). If you change the configuration and rerun, choose a fresh `test_root` such as `"$HOME/lammps-test/$tag-retry1"`. The installer requires a new prefix for each variant or rebuild.

## Load the installed LAMMPS module

The installer writes a Tcl modulefile under `<prefix>/modulefiles/lammps/<release>-<compiler>-<target>`, using the resolved tag for `<release>`. `--module-root` publishes a link under a directory you can add to `MODULEPATH`, such as the shared application module tree. Set `--module-version` to choose a name independently of the release and install path. For example, `--module-version h200-gnu` creates the module `lammps/h200-gnu`. The installer prints the module name and prerequisites, and records both in `build-info.json`.

Choose the programming environment yourself using your site's normal master module or module commands. A GNU build requires the matching `PrgEnv-gnu` and Cray MPICH. A Cray build requires the matching `PrgEnv-cray` and Cray MPICH. GPU builds also require the matching CUDA module. The installer records the versions exposed by the module system at build time, including loaded CPE and GCC or CCE modules. An application module that finds a missing prerequisite stops and lists what the user needs to load. With a matching environment it adds the installation's `bin` directory to `PATH`. [Lmod Tcl modulefiles](https://lmod.readthedocs.io/en/latest/051_tcl_modulefiles.html) · [Environment Modules modulefiles](https://modules.readthedocs.io/en/latest/modulefile.html)

For example, from a login shell with `PrgEnv-cray` loaded, switch to the GNU environment if that matches the build. Use the exact versions reported by the installer if the site defaults differ. Some sites load CUDA through `craype-accel-nvidia90`.

```bash
module swap PrgEnv-cray PrgEnv-gnu
module list
# Load any remaining required modules reported by the installer.
module use "$test_root/modulefiles"
module load "lammps/$tag-gnu-gpu"
command -v lmp_kokkos_cuda_cray
```

In a fresh session, set `tag` and `test_root` to the values used during the home build. For shared installs, use the site's application module directory. When switching programming environments, unload the application module and load the variant built for the new environment.

CMake adds eligible linker search paths to the installed runtime search path. Cray MPICH and CUDA can also load libraries through dependencies of the binary, and the runtime environment can affect which copies the loader selects. Keep the module checks and verify actual linkage through the Slurm smoke tests. [CMake install RPATH](https://cmake.org/cmake/help/latest/variable/CMAKE_INSTALL_RPATH_USE_LINK_PATH.html) · [Linux dynamic linker](https://man7.org/linux/man-pages/man8/ld.so.8.html)

## Run a Slurm smoke test

From the checkout or extracted bundle, submit `smoke.sbatch` against the home binaries. The job loads the runtime modules for the selected build, checks Cray MPICH and GPU GTL linkage, then runs ten steps of a small Lennard-Jones case. `sbatch --wait` reports the job's exit status. For an existing install after returning to a fresh shell, recover its release, compiler, and prerequisite modules from `build-info.json` under each variant's prefix. Set `PRGENV_MODULE`, `CRAY_MPI_MODULE`, and `CUDA_MODULE` if the build used versions different from the defaults. [Slurm sbatch](https://slurm.schedmd.com/sbatch.html) · [LAMMPS Kokkos runtime options](https://docs.lammps.org/Speed_kokkos.html)

Each job runs in `lammps-smoke-<jobid>/` under the directory where you submitted it. To place the run directories elsewhere, export `LAMMPS_RUN_ROOT` before submitting. Use a filesystem visible to the login and compute nodes. A relative root is resolved from the submission directory. Requeued attempts use a `-restart-<count>` suffix.

```bash
export LAMMPS_RUN_ROOT="$HOME/lammps-runs"
```

Once the job starts, the usual Slurm output file points to `batch.log`, which holds the job ID, module and linkage diagnostics, and combined stdout and stderr. `lammps.out` holds the simulation stdout after launch, and relative simulation output paths are written in the same run directory. Use absolute paths for any input files referenced by extra `srun` flags. Slurm can report startup errors in its usual output file before the run directory is created.

```bash
tag=stable_30Sep2026_update1
compiler=gnu
smoke_root="$HOME/lammps-test/$tag"
account=YOUR_PROJECT
cpu_partition=YOUR_CPU_PARTITION
gpu_partition=YOUR_H200_PARTITION
gpu_gres=gpu:YOUR_H200_GRES_TYPE:1

sbatch --wait -A "$account" -p "$cpu_partition" -n 2 smoke.sbatch \
  "$compiler" cpu "$smoke_root/$compiler-cpu/bin/lmp"

MPICH_GPU_SUPPORT_ENABLED=0 GPUS_PER_NODE=1 \
  sbatch --wait -A "$account" -p "$gpu_partition" -n 1 --gres="$gpu_gres" smoke.sbatch \
  "$compiler" gpu "$smoke_root/$compiler-gpu/bin/lmp_kokkos_cuda_cray"
```

### Two H200 GPUs across two nodes

Check the site's GPU partition and GRES spelling with `sinfo -o '%P %G'`. Request one GPU on each of two nodes and one MPI rank on each node. The Kokkos `g` value is the number of GPUs **per node**, so `GPUS_PER_NODE=1` is correct for this test even though the allocation contains two GPUs. Enable GPU-aware MPI in both Cray MPICH and Kokkos. The [node selection example below](#use-both-h200-gpus-on-each-of-two-nodes) also applies to this layout.

```bash
MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0 MPICH_GPU_SUPPORT_ENABLED=1 GPUS_PER_NODE=1 \
  sbatch --wait -A "$account" -p "$gpu_partition" \
    --nodes=2 --ntasks=2 --ntasks-per-node=1 --gres="$gpu_gres" \
    smoke.sbatch "$compiler" gpu "$smoke_root/$compiler-gpu/bin/lmp_kokkos_cuda_cray" \
    --nodes=2 --ntasks-per-node=1 --gpu-bind=none --kill-on-bad-exit=1
```

For comparison, run two GPUs on a single node if the partition supports it:

```bash
MPICH_GPU_SUPPORT_ENABLED=1 GPUS_PER_NODE=2 \
  sbatch --wait -A "$account" -p "$gpu_partition" \
    --nodes=1 --ntasks=2 --ntasks-per-node=2 --gres=gpu:YOUR_H200_GRES_TYPE:2 \
    smoke.sbatch "$compiler" gpu "$smoke_root/$compiler-gpu/bin/lmp_kokkos_cuda_cray" \
    --nodes=1 --ntasks-per-node=2 --gpu-bind=none
```

### Use both H200 GPUs on each of two nodes

Allocate two GPUs per node and launch two MPI ranks per node, for four GPUs and four ranks in total. Keep both allocated GPUs visible to the ranks on each node so Kokkos can select its GPU from the local MPI rank.

```bash
gpu_gres_two=gpu:YOUR_H200_GRES_TYPE:2
node_options=()
# node_options=(--nodelist=NODE_A,NODE_B)  # Request two known-good H200 nodes.
# node_options=(--exclude=NODE_X)          # Let Slurm choose while avoiding this node.

MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0 MPICH_GPU_SUPPORT_ENABLED=1 GPUS_PER_NODE=2 \
  sbatch --wait -A "$account" -p "$gpu_partition" \
    --nodes=2 --ntasks=4 --ntasks-per-node=2 --gres="$gpu_gres_two" \
    "${node_options[@]}" \
    smoke.sbatch "$compiler" gpu "$smoke_root/$compiler-gpu/bin/lmp_kokkos_cuda_cray" \
    --nodes=2 --ntasks-per-node=2 --gpu-bind=none --kill-on-bad-exit=1
```

To select a pair or exclude a node, replace the hostnames and uncomment the corresponding `node_options` assignment. These allocation options go before `smoke.sbatch`. Put `--kill-on-bad-exit=1` after the LAMMPS binary so the wrapper forwards it to `srun`, which stops the remaining ranks promptly when one exits with an error. `MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0` keeps the Cray MPICH NIC symmetry check enabled. [Slurm allocation options](https://slurm.schedmd.com/sbatch.html) · [Slurm step options](https://slurm.schedmd.com/srun.html) · [Cray MPICH NIC settings](https://cpe.ext.hpe.com/docs/25.09/mpt/mpich/intro_mpi.html)

The smoke script prints its full launch command in the job log. In an existing two-node allocation with the corresponding modules loaded, the equivalent direct command is:

```bash
export MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0 MPICH_GPU_SUPPORT_ENABLED=1
srun --nodes=2 --ntasks=4 --ntasks-per-node=2 --gpu-bind=none --kill-on-bad-exit=1 \
  "$smoke_root/$compiler-gpu/bin/lmp_kokkos_cuda_cray" \
  -k on g 2 -sf kk -pk kokkos gpu/aware on \
  -var lj_style lj/cut/kk -log none -in in.smoke
```

The `-k on g 2` argument initializes Kokkos for two GPUs per node, `-sf kk` selects Kokkos styles when available, and `-pk kokkos gpu/aware on` enables GPU-aware MPI communication. The four-rank smoke test should report two GPUs per node and one completed run with four MPI processes. Run the same commands with one node and two tasks to test both GPUs on a single node. [LAMMPS Kokkos GPU execution](https://docs.lammps.org/Speed_kokkos.html)

Pass `--mpi=PLUGIN` after the binary if your site requires a specific Slurm MPI plugin. An existing interactive allocation can use `source ./load-env.sh gnu gpu` and `./smoke.sh gpu /path/to/lmp_kokkos_cuda_cray`.

Check `lammps-smoke-<jobid>/batch.log` for resolved Cray MPICH and CUDA GTL libraries and the `GPU smoke passed` summary. In `lammps.out`, `will use up to ... GPU(s) per node` reports the Kokkos GPU request. The `lj/cut/kk` neighbor list reports `kokkos_device` when it runs on the device. The test also checks for one completed `Loop time of` line and the intended count on the `MPI tasks` line. Verify the application step's actual node and task counts with `sacct -j <jobid> --format=JobID,State,ExitCode,NNodes,NTasks,NodeList,AllocTRES`. With two nodes and both GPUs per node, expect four MPI tasks and four GPUs allocated in total. If Cray MPICH reports mismatched NIC counts during startup, retry on a known-good pair and send site support the job ID, node names, and NIC counts from `batch.log`. For a GPU-aware MPI failure on a matching pair, repeat the same two-node command with `MPICH_GPU_SUPPORT_ENABLED=0` to test host-staged MPI communication. These small simulations validate application startup and communication with the selected layout. [Slurm GRES allocation](https://slurm.schedmd.com/sbatch.html) · [Slurm accounting](https://slurm.schedmd.com/sacct.html)

For an optional CXI diagnostic, export `MPICH_OFI_VERBOSE=1` and `MPICH_OFI_NIC_VERBOSE=2` before submitting. Look in `batch.log` for the libfabric provider and rank-to-NIC assignment. For a longer test, `MPICH_OFI_CXI_COUNTER_REPORT=2` adds Slingshot counters. These show network activity. Use the Kokkos device output to verify GPU computation. [Cray MPICH diagnostics](https://cpe.ext.hpe.com/docs/25.09/mpt/mpich/intro_mpi.html)

### Verify GPU-aware MPI buffers

The regular GPU smoke test checks Kokkos device execution. Run the optional MPI buffer audit to check what LAMMPS passes to Cray MPI. The audit builds a small profiling library with the job's Cray and CUDA toolchain and loads it in the LAMMPS ranks.

Run this on a matching pair of H200 nodes with one rank and one GPU per node. The first job enables GPU-aware MPI. The second runs the same test with host staging. If needed, add the same verified host pair to `node_options` for both jobs. [MPI profiling interface](https://www.mpi-forum.org/docs/mpi-4.1/mpi41-report/node403.htm) · [CUDA pointer attributes](https://docs.nvidia.com/cuda/archive/12.9.0/cuda-runtime-api/structcudaPointerAttributes.html)

```bash
node_options=()
# node_options=(--nodelist=NODE_A,NODE_B)

for gpu_aware in 1 0; do
  LAMMPS_MPI_BUFFER_AUDIT=1 MPICH_OFI_SKIP_NIC_SYMMETRY_TEST=0 \
    MPICH_GPU_SUPPORT_ENABLED="$gpu_aware" GPUS_PER_NODE=1 \
    sbatch --wait -A "$account" -p "$gpu_partition" \
      --nodes=2 --ntasks=2 --ntasks-per-node=1 --gres="$gpu_gres" \
      "${node_options[@]}" \
      smoke.sbatch "$compiler" gpu "$smoke_root/$compiler-gpu/bin/lmp_kokkos_cuda_cray" \
      --nodes=2 --ntasks-per-node=1 --gpu-bind=none --kill-on-bad-exit=1
done
```

Check each `batch.log` for two `GPU_MPI_AUDIT` rows with distinct hosts and a passing audit. The first job must report positive `device_send` and `device_recv` counts on both nodes. The host-staged job must report MPI calls with zero device-buffer counts. The audit observes CUDA device buffers at the MPI API. CXI provider tracing is separate evidence for the on-wire protocol and whether a transfer uses direct GPU-to-NIC RDMA. [Cray MPI diagnostics](https://cpe.ext.hpe.com/docs/25.09/mpt/mpich/intro_mpi.html) · [CXI provider protocols](https://ofiwg.github.io/libfabric/main/man/fi_cxi.7.html)

## Build and install in the shared software tree

After the home tests pass, rebuild the validated variants using the same source bundle, compiler, modules, and package configuration. Keep any `--packages` argument that you used for the rehearsal. Set `APP_ROOT` to the site's writable LAMMPS software directory. CMake configures each build for its final install prefix, and the installer stages the files before publishing them there.

Match your existing site layout by setting the install prefix and module name independently. In this example, the module and directory version use the upstream date and update number (`30Sep2026_update1`), with distinct names for the CPU and GPU variants. The executable names can stay the same between releases.

```bash
tag=stable_30Sep2026_update1
version=${tag#*_}
compiler=gnu
APP_ROOT=/path/to/existing/lammps
APP_MODULE_ROOT=/path/to/site/modulefiles
APP_GROUP=YOUR_SOFTWARE_GROUP
shared_root="$APP_ROOT/$version"

for target in cpu gpu; do
  python3 install.py --offline --release "$tag" \
    --compiler "$compiler" --target "$target" \
    --prefix "$shared_root/$compiler-$target" \
    --module-root "$APP_MODULE_ROOT" \
    --module-version "$version-$compiler-$target" \
    --group "$APP_GROUP" \
    --build-root "$BUILD_ROOT" --jobs 8 || break
done
```

Use `--online` instead of `--offline` if the validated release can be downloaded on the build node. Supply the same explicit tag. You can choose any new site-specific prefix and module version. Existing installations and module names are protected from replacement.

As with the Gmsh and ADMesh installer, the published tree is assigned to `--group` (the effective Unix group when omitted). Newly created shared parent directories and installed directories use `2775`, executables use `0775`, and ordinary files, including the modulefile, use `0664`. Symbolic links are assigned to the same group without following their targets. Existing site-owned ancestors keep their permissions and group. Build work directories and logs remain private. The selected group and public module path are recorded in `build-info.json`.

For the example GNU/H200 module, the resulting paths are:

```text
<APP_ROOT>/30Sep2026_update1/gnu-gpu/bin/lmp_kokkos_cuda_cray
<APP_ROOT>/30Sep2026_update1/gnu-gpu/modulefiles/lammps/30Sep2026_update1-gnu-gpu
<APP_MODULE_ROOT>/lammps/30Sep2026_update1-gnu-gpu -> the modulefile above
```

### Build a feature release online

For a feature release, pass its full `patch_...` tag to `--release`. The installer resolves `latest` to a stable release. This example builds the GNU CPU and H200 Kokkos GPU variants of `patch_13Nov2026` using the site paths and group set above. [LAMMPS feature release](https://github.com/lammps/lammps/releases/tag/patch_13Nov2026)

```bash
tag=patch_13Nov2026
site_version=13Nov2026-fran
cpu_module_version=13Nov2026-gnu-cpu
gpu_module_version=13Nov2026-h200
compiler=gnu
shared_root="$APP_ROOT/$site_version"

(
  build_variant() {
    local target=$1 module_version=$2

    python3 install.py --online --release "$tag" \
      --compiler "$compiler" --target "$target" \
      --prefix "$shared_root/$compiler-$target" \
      --module-root "$APP_MODULE_ROOT" \
      --module-version "$module_version" \
      --group "$APP_GROUP" \
      --build-root "$BUILD_ROOT" --jobs 8
  }

  build_variant cpu "$cpu_module_version" &&
    build_variant gpu "$gpu_module_version"
)
```

The GPU build starts after the CPU install succeeds. Set `site_version` to choose the parent directory under `APP_ROOT`. Set `cpu_module_version` and `gpu_module_version` to choose the labels users load independently. This example publishes `lammps/13Nov2026-gnu-cpu` and `lammps/13Nov2026-h200`. Each executable reports the upstream LAMMPS version, and its `build-info.json` records the exact source tag.

### Validate the shared installation and publish user examples

Set `smoke_root="$shared_root"` and repeat the Slurm checks for each shared binary you built. For the same release, compare the home and shared `build-info.json` files to confirm the source archive, package configuration, and required modules match. If you chose a newer feature release for the shared build, use the same test layout against the new binaries.

#### Generate user examples from an existing install

Run the generator on the login node with Python 3.8 or newer after validating the shared builds. Pass the existing `shared_root` containing your installed CPU and GPU variants. The generator reads their `build-info.json` files and writes a named `.sbatch` script and `in.smoke` under each variant's `examples/` directory. For `patch_13Nov2026`, the filenames are `LAMMPS_13Nov2026_CPU_FRAN.sbatch` and `LAMMPS_13Nov2026_GPU_FRAN.sbatch`. Stable update suffixes such as `_update1` are included in the filename.

```bash
python3 write-example.py --generate-only "$shared_root" \
  --cpu-partition "$cpu_partition" --gpu-partition "$gpu_partition" \
  --gres gpu:2 --kokkos-gpus-per-node 2
```

On Fran's AI/ML partition, `gpu:2` reserves two GPUs per node. The example runs four MPI ranks across two exclusive nodes and uses both GPUs on each node, with one rank per GPU. Set `--kokkos-gpus-per-node 1` to use one GPU per node with the same reservation. The CPU example runs 192 ranks on one node, one per physical core. [Fran hardware](https://centers.hpc.mil/systems/hardware.html) · [LAMMPS Kokkos](https://docs.lammps.org/Speed_kokkos.html)

To regenerate just one example, pass that variant's installed directory, its executable, or its `build-info.json`. A single-variant path writes under `lammps-examples/` in the current directory. Set `LAMMPS_EXAMPLE_DIR` to override the output location for either form.

Each example uses the module and executable names recorded at install time. Submit from Fran's default Cray module environment with the shared module tree available. The GNU job swaps to `PrgEnv-gnu`, and the GPU job loads the Hopper accelerator and CUDA modules. Examples published under a shared install inherit its group and permissions.

A successful `smoke.sbatch` run also generates an example from its tested layout. Set `LAMMPS_EXAMPLE_DIR` to publish it in a specific directory and `LAMMPS_EXAMPLE_GRES` to set the GPU reservation independently of `GPUS_PER_NODE`.

Give each user the directory printed by the generator. They can copy the two files to a writable location and submit the included smoke input or pass an input of their own.

```bash
cp -r /path/to/generated/example "$SCRATCH/lammps-example"
cd "$SCRATCH/lammps-example"
sbatch -A YOUR_PROJECT LAMMPS_13Nov2026_GPU_FRAN.sbatch
# Use a different input file:
sbatch -A YOUR_PROJECT LAMMPS_13Nov2026_GPU_FRAN.sbatch in.my_simulation
```

Use `sbatch --export=ALL` to request submission-environment inheritance explicitly. The example requests five minutes. Adjust its allocation and matching `srun` or Kokkos options for larger jobs.

## Build online

The online installer downloads the latest stable upstream source asset and verifies its upstream SHA-256. For a home trial that you will reproduce later, use an explicit release tag.

```bash
python3 install.py --online --release stable_30Sep2026_update1 --compiler gnu --target cpu \
  --prefix "$HOME/lammps-test/stable_30Sep2026_update1/gnu-cpu" \
  --build-root "$BUILD_ROOT" --jobs 8
```

## Select packages

Edit `packages.cmake`, or make separate copies for CPU and GPU and pass `--packages /path/to/file.cmake` to `install.py`. Add or change entries with the standard LAMMPS CMake package names.

```cmake
set(PKG_REAXFF ON CACHE BOOL "")
```

You can carry a customized default in the transfer bundle with `prepare.py --packages /path/to/file.cmake`. For offline builds, point packages that need external libraries to compatible, locally installed dependencies using `CMAKE_PREFIX_PATH` or their package-specific variables. The default bundle stages the pinned ML-PACE evaluator automatically. If you deliberately omit that archive, ML-PACE can use an installed `pace` or sources staged via `LOCAL_ML-PACE`. Online builds use the upstream CMake dependency handling. Stage any additional potential files required by your inputs. The offline installer disables upstream `DOWNLOAD_*` defaults and FetchContent retrieval. [LAMMPS package selection](https://docs.lammps.org/Build_package.html) · [Package dependencies](https://docs.lammps.org/Build_extras.html)
