# Using Polaris (ALCF, Argonne)

Polaris has 560 nodes, each with 4 × A100-SXM4-40GB GPUs and one AMD EPYC Milan CPU (32 cores).
It uses **PBS Pro** (`qsub`, `qstat`), Cray's `mpiexec` (PALS) and **Cray MPICH**, not OpenMPI.
Status: platform tests passed on 1 and 4 GPUs (Dec 10, 2026; Oceananigans 0.118.3, Julia 1.13.2):
4 GPUs match 1 GPU (`hydro_box` 7.4e-13 as on Trillium, the others bitwise or ~1e-14), and GPU
arrays go through Cray MPICH.

## What is different from the other machines

| | pelee, rondeau | Polaris |
| --- | --- | --- |
| Environment | `env/fluidsgpu.sh` | `env/polaris.sh` |
| MPI | OpenMPI (`OCEAN_MPI_FAMILY=openmpi`) | Cray MPICH 9.1 (`OCEAN_MPI_FAMILY=mpich`), GPU-aware with `MPICH_GPU_SUPPORT_ENABLED=1` |
| MPI setup | `use_system_binary` + `OpenMPI_jll` redirect | `use_system_binary(vendor="cray")`, which also preloads `libmpi_gtl_cuda` |
| Julia | 1.13.2, our own install | 1.13.2, our own install (ALCF's modules stop at 1.12) |
| Running | `tools/run_local.sh` | `tools/run_local.sh` inside an interactive job (`qsub -I`), on its node |
| Depot, Julia, results | shared bow.math drive | `/eagle/<project>/$USER` (project `Julia` by default: `OCEAN_PBS_ACCOUNT`) |
| Internet | yes | login nodes; compute nodes only through ALCF's proxy |
| NVIDIA driver | 610.57 (pelee) | 580.65 (CUDA 13.0): no CUDA version pinning needed |

`run_local.sh` launches ranks with `mpiexec -n N --ppn N --depth 8 --cpu-bind depth` (ALCF's
recommendation for 4 ranks per node), gives rank *i* its own GPU through `PMI_LOCAL_RANK`, and
picks GPUs in reverse order (3, 2, 1, 0) as ALCF's `set_affinity_gpu_polaris.sh` does: with that
binding, rank 0's cores are next to GPU 3. On Polaris a 1-GPU run also goes through `mpiexec -n 1`.

## One-time setup (login node)

```bash
mkdir -p /eagle/Julia/$USER && cd /eagle/Julia/$USER
git clone git@github.com:francispoulin/oceananigans-hpc.git
echo "alias ocean_setup='source /eagle/Julia/$USER/oceananigans-hpc/env/ocean_setup.sh'" >> ~/.bashrc
source ~/.bashrc
cd oceananigans-hpc
ocean_setup                    # warns that Julia 1.13.2 is not installed yet: expected
bash setup/install_julia.sh    # Julia into /eagle/Julia/$USER/software
ocean_setup                    # now uses that julia
bash setup/setup.sh            # packages, Cray MPICH (prints libmpi, abi, preloads)
bash setup/setup_viz.sh        # plotting environment
bash tools/check_env.sh        # should end with "All checks OK."
```

In step 2 of `setup.sh`, `preloads` must list the CUDA runtime (`libcudart.so.13`, from the `cuda`
module) and then `libmpi_gtl_cuda.so`, both by full path. Cray's GPU library needs that runtime, and
the `cuda` module does not put it on `LD_LIBRARY_PATH`; `env/polaris.sh` finds both
(`OCEAN_MPI_PRELOADS`), after loading `cuda` and `craype-accel-nvidia80`.

## Running the tests (interactive job)

```bash
qsub -I -l select=1,walltime=0:30:00,filesystems=home:eagle -A Julia -q debug
ocean_setup
cd $OCEAN_HPC_ROOT && bash tools/run_tests.sh --gpus "1 4"
```

The debug queue allows one queued job per user; `qstat -f <job> | grep comment` says why a job waits.

## Known open points

- **Julia's MPICH is loaded but not used.** NetCDF and HDF5 load their MPICH build, which brings
  Julia's own `MPICH_jll` (`libmpi.so.12`) next to Cray's library. It cannot be redirected as
  `OpenMPI_jll` is on the other machines: Cray's library is named `libmpi_nvidia.so.12`, so NetCDF
  would no longer find a `libmpi.so.12`. It does no harm: MPI starts with Cray's library, and the
  4-GPU tests pass, NetCDF output included (one file per rank, no MPI through HDF5). `single_mpi`
  accepts exactly this case and fails on anything else. It *would* matter for parallel HDF5/NetCDF
  I/O (one file written by all ranks), which Oceananigans does not use.
- XALT (ALCF's usage tracker) is preloaded into every program (`LD_PRELOAD`). It is left alone unless
  it causes trouble.
- PBS batch job scripts (`jobs/` are Slurm only) are not written yet: runs are interactive for now.
