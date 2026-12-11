#!/bin/bash
# One-time setup on a LOGIN node (it needs internet access). From the repository root:
#
#     bash setup/setup.sh
#
# Steps:
#   1. install the packages (exact tested versions if Manifest.toml is present)
#   2. make MPI.jl use the system MPI (MPIPreferences)
#   3. OpenMPI machines: redirect OpenMPI_jll, which NetCDF/HDF5 load, to the same system library
#      (Cray MPICH, Polaris: nothing to redirect; tests/platform.jl's single_mpi checks that)
#   4. precompile
#   5. load the main packages; 6. where this machine has a GPU, check that CUDA works on it
# It writes LocalPreferences.toml (machine-specific, so not under version control).

[[ "${1:-}" == -h || "${1:-}" == --help ]] && { sed -n '2,/^[^#]/{/^#SBATCH/d;/^# *shellcheck/d;s/^# \{0,1\}//p;}' "$0"; exit 0; }   # -h: usage
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source env/ocean_setup.sh

export OPENBLAS_NUM_THREADS=1

set -eo pipefail          # after loading modules, as module commands can return harmless errors

# The system MPI library (OCEAN_MPI_ROOT is set by the env file). Alliance modules don't
# set LD_LIBRARY_PATH, so Julia can't find libmpi by searching; we pass its folder explicitly.
MPILIB_DIR="$OCEAN_MPI_ROOT/lib"
LIBMPI="$MPILIB_DIR/libmpi.so"
if [[ -z "$OCEAN_MPI_ROOT" || ! -f "$LIBMPI" ]]; then
    echo "ERROR: cannot find the system libmpi ('$LIBMPI'). Is the MPI module loaded?"
    exit 1
fi

echo "== 1. Packages"
if [[ -f Manifest.toml ]]; then
    julia --project=. -e 'using Pkg; Pkg.instantiate()'
else
    julia --project=. -e 'using Pkg; Pkg.add(["Oceananigans", "CUDA", "MPI", "MPIPreferences",
                                              "OpenMPI_jll", "Preferences", "NCDatasets", "JLD2"])'
fi

if [[ "${OCEAN_MPI_FAMILY:-openmpi}" == mpich ]]; then
    # Cray MPICH (Polaris): vendor="cray" asks the Cray compiler wrapper (cc) which MPI library it
    # links, and which GPU transfer library (libmpi_gtl_cuda) must be loaded before it; MPI.jl then
    # loads that library first whenever MPICH_GPU_SUPPORT_ENABLED=1 (set by the env file).
    echo "== 2. MPI.jl -> system Cray MPICH ($MPILIB_DIR)"
    julia --project=. -e "using MPIPreferences
                          MPIPreferences.use_system_binary(; vendor=\"cray\", extra_paths=[\"$MPILIB_DIR\"])"
    # Load the GPU library and the CUDA runtime it needs by full path (OCEAN_MPI_PRELOADS: env/polaris.sh).
    [[ -n "${OCEAN_MPI_PRELOADS:-}" ]] || { echo "ERROR: OCEAN_MPI_PRELOADS not set (see the ocean_setup warning)"; exit 1; }
    julia --project=. -e 'using Preferences, MPIPreferences
        set_preferences!(MPIPreferences, "preloads" => split(ENV["OCEAN_MPI_PRELOADS"], ":"),
                         "preloads_env_switch" => "MPICH_GPU_SUPPORT_ENABLED"; force=true)'
    julia --project=. -e 'using MPIPreferences; p = MPIPreferences
                          println("   libmpi = ", p.System.libmpi, ", abi = ", p.abi, ", preloads = ", p.System.preloads)'
    echo "== 3. (OpenMPI only: nothing to redirect for Cray MPICH)"
else
    echo "== 2. MPI.jl -> system OpenMPI ($MPILIB_DIR)"
    julia --project=. -e "using MPIPreferences
                          MPIPreferences.use_system_binary(; extra_paths=[\"$MPILIB_DIR\"])"

    echo "== 3. OpenMPI_jll -> system OpenMPI library"
    julia --project=. -e "using Preferences, OpenMPI_jll
                          set_preferences!(OpenMPI_jll, \"libmpi_path\" => \"$LIBMPI\"; force=true)"
    # The preference takes effect in a new Julia session:
    julia --project=. -e 'using OpenMPI_jll; println("   OpenMPI_jll.libmpi_path = ", OpenMPI_jll.libmpi_path)'
fi

echo "== 4. Precompile"
julia --project=. -e 'using Pkg; Pkg.precompile()'

echo "== 5. Check that the main packages load"
julia --project=. -e 'using Oceananigans, CUDA, MPI, NCDatasets; println("   imports OK")'

echo "== 6. GPU"
# Loading CUDA is not enough: with a too-old NVIDIA driver it loads but cannot run (rondeau, Nov 6:
# driver 550 refuses the CUDA 13 forward-compatible driver). Most Alliance login nodes have no GPU
# (Trillium's trig-login01 has); the tests check the GPU there.
if nvidia-smi -L >/dev/null 2>&1; then
    julia --project=. -e 'using CUDA
        CUDA.functional() || (println("   CUDA does not work on this GPU: run with JULIA_DEBUG=CUDA_Driver_jll for why (often the NVIDIA driver is too old for the CUDA runtime)"); exit(1))
        println("   CUDA works: runtime ", CUDA.runtime_version(), ", driver ", CUDA.driver_version(), ", ", CUDA.name(CUDA.device()))'
else
    echo "   no GPU on this node (login node): checked by the tests instead"
fi

echo
echo "Setup done. The library above must be the system MPI ($OCEAN_MPI_ROOT), not in your Julia depot."
if [[ -z "${OCEAN_UPDATING:-}" ]]; then          # set by setup/update.sh, which says what comes next
    if [[ -n "${CC_CLUSTER:-}" ]]; then
        echo "Next: sbatch jobs/hello_cpu.sh, then jobs/hello_gpu.sh, then jobs/checks.sh"
    elif [[ "${OCEAN_MACHINE:-}" == polaris ]]; then
        echo "Next, in an interactive job (docs/polaris.md): bash tools/run_tests.sh"
    else
        echo "Next: bash tools/run_tests.sh"
    fi
fi
