#!/bin/bash
# Environment for Oceananigans on Polaris (ALCF, Argonne): 4x A100-SXM4-40GB per node, Cray MPICH,
# PBS Pro. Don't run or source it directly; source env/ocean_setup.sh, which sources this file on
# Polaris login and compute nodes:
#
#     source env/ocean_setup.sh
#
# Differences from the other machines (docs/polaris.md): the MPI is Cray MPICH, not OpenMPI
# (OCEAN_MPI_FAMILY=mpich), jobs go through PBS (qsub) and are launched with Cray's mpiexec (PALS),
# compute nodes have no direct internet, and the depot lives in the project's Eagle folder.

_polaris_depot="${JULIA_DEPOT_PATH%%:*}"      # remember the user's depot before loading modules

# ---- MACHINE-SPECIFIC ------------------------------------------------------------------
# The default environment (PrgEnv-nvidia, cray-mpich, craype-network-ofi) is kept. One addition:
# craype-accel-nvidia80 (A100) makes the Cray compiler wrapper link the GPU transfer library
# (libmpi_gtl_cuda). setup/setup.sh asks the wrapper which libraries it links
# (MPIPreferences.use_system_binary(vendor="cray")) and has Julia load that library before libmpi;
# without it Cray MPICH refuses GPU buffers. It requires a cuda module first ("At least one of these
# module(s) must be loaded: cuda >= 11.0", Dec 10): the default, cuda/13.0, matches the driver (580, CUDA 13.0).
module load cuda 2>/dev/null || echo "polaris.sh: could not load the cuda module" >&2
module load craype-accel-nvidia80 2>/dev/null ||
    echo "polaris.sh: could not load craype-accel-nvidia80 (GPU-aware MPI needs it)" >&2

# The GPU transfer library needs the CUDA runtime (libcudart.so.13), which the cuda module does not put
# on LD_LIBRARY_PATH (Cray modules don't): `ldd libmpi_gtl_cuda.so` says "not found" (Dec 10). So
# setup/setup.sh and configure_mpi.sh have MPI.jl load both by full path, the runtime first:
# OCEAN_MPI_PRELOADS (":"-separated). LD_LIBRARY_PATH stays clean, so CUDA.jl keeps its own libraries.
_polaris_gtl_dir="$(cc --cray-print-opts=all 2>/dev/null | tr ' ,' '\n' | sed -n 's/^-L\(.*gtl.*\)$/\1/p' | head -1)"
_polaris_gtl="$_polaris_gtl_dir/libmpi_gtl_cuda.so"
_polaris_cudart="$(readelf -d "$_polaris_gtl" 2>/dev/null | sed -n 's/.*NEEDED.*\[\(libcudart[^]]*\)\].*/\1/p')"
if [[ -f "$_polaris_gtl" && -n "$_polaris_cudart" && -f "${CUDA_HOME:-}/lib64/$_polaris_cudart" ]]; then
    export OCEAN_MPI_PRELOADS="$CUDA_HOME/lib64/$_polaris_cudart:$_polaris_gtl"
else
    echo "polaris.sh: could not find the GPU transfer library or its CUDA runtime (gtl='$_polaris_gtl', cudart='$_polaris_cudart', CUDA_HOME='${CUDA_HOME:-}')" >&2
fi
unset _polaris_gtl_dir _polaris_gtl _polaris_cudart

# GPU buffers through MPI (CUDA-aware MPI). Also the switch MPIPreferences uses to load the
# library above (its preloads_env_switch).
export MPICH_GPU_SUPPORT_ENABLED=1

# ALCF allocation (project). Used for the depot's folder and by job scripts (qsub -A).
export OCEAN_PBS_ACCOUNT="${OCEAN_PBS_ACCOUNT:-Julia}"

# Depot, Julia, data and results in your own folder of the project's Eagle space (ALCF: not $HOME,
# which is small). Create it once: mkdir -p /eagle/$OCEAN_PBS_ACCOUNT/$USER
_polaris_base="/eagle/$OCEAN_PBS_ACCOUNT/$USER"
[[ -d "$_polaris_base" ]] || echo "polaris.sh: $_polaris_base does not exist; create it: mkdir -p $_polaris_base" >&2
_polaris_default_depot="$_polaris_base/julia_depot"
# ----------------------------------------------------------------------------------------

export OCEAN_MACHINE="polaris"
export OCEAN_MPI_FAMILY="mpich"

# Cray MPICH: $CRAY_MPICH_DIR/lib/libmpi.so (set by the cray-mpich module). No OPAL_PREFIX: that
# is OpenMPI's (src/drac_mpi.jl).
export OCEAN_MPI_ROOT="${CRAY_MPICH_DIR:-}"
[[ -f "$OCEAN_MPI_ROOT/lib/libmpi.so" ]] || echo "polaris.sh: no libmpi.so under CRAY_MPICH_DIR='$OCEAN_MPI_ROOT' (cray-mpich module?)" >&2
unset OPAL_PREFIX

export OCEAN_HPC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# JULIA_DEPOT_PATH is "<depot>:" (see env/drac.sh). OCEAN_DEPOT is the depot itself.
export OCEAN_DEPOT="${_polaris_depot:-$_polaris_default_depot}"
export JULIA_DEPOT_PATH="$OCEAN_DEPOT:"
export JULIA_NUM_THREADS="${JULIA_NUM_THREADS:-1}"
export JULIA_NUM_PRECOMPILE_TASKS="${JULIA_NUM_PRECOMPILE_TASKS:-2}"
# CUDA-aware MPI between processes needs CUDA.jl's memory pool off (see env/drac.sh).
export JULIA_CUDA_MEMORY_POOL="${JULIA_CUDA_MEMORY_POOL:-none}"

unset _polaris_depot _polaris_default_depot

# Julia on PATH (env/julia.sh): $OCEAN_SOFTWARE_DIR/julia-<version>, next to the depot. Until it is
# installed, ALCF's julia module (1.12 at most: not the platform's version).
[[ ":${MODULEPATH:-}:" == *:/soft/modulefiles:* ]] || module use /soft/modulefiles 2>/dev/null
_ocean_julia_module="julia"
source "$OCEAN_HPC_ROOT/env/julia.sh"

echo "oceananigans-hpc environment ($OCEAN_MACHINE, $(hostname -s)): repo=$OCEAN_HPC_ROOT, depot=$JULIA_DEPOT_PATH"

# Ocean data: next to the depot. Download on a login node (compute nodes have no direct internet).
export OCEAN_DATA_DIR="${OCEAN_DATA_DIR:-$(dirname "$OCEAN_DEPOT")/ocean_data}"
export NUMERICALEARTH_DATA_DIRECTORY="${NUMERICALEARTH_DATA_DIRECTORY:-$OCEAN_DATA_DIR}"
echo "  ocean data: $OCEAN_DATA_DIR"

# Simulation output: the same shape as elsewhere (.../$USER/results), in the Eagle folder.
export OCEAN_RESULTS_ROOT="${OCEAN_RESULTS_ROOT:-$_polaris_base/results}"
echo "  results: $OCEAN_RESULTS_ROOT"
unset _polaris_base
