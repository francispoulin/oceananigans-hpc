# Minimal example: a HydrostaticFreeSurfaceModel split in x across 2 ranks vs the same model unsplit,
# after one time step. Oceananigans 0.117.2: bitwise identical (on 1, 2 and 4 GPUs). 0.118.2: the
# split run differs by ~1e-5 after one step, largest at the north wall (last j) near the top, in every
# x column (not only next to the rank boundary). Prints, per variant, the largest relative difference
# of u, v, w, b and η, and where the largest one is.
#
#   mpiexec -n 2 julia --project=<env> mwe_split_hydrostatic.jl        # CPU
#   mpiexec -n 2 julia --project=<env> mwe_split_hydrostatic.jl gpu    # GPU, one per rank

using MPI
MPI.Init()
using Oceananigans, Printf
const on_gpu = get(ARGS, 1, "cpu") == "gpu"
on_gpu && @eval using CUDA
child_arch() = on_gpu ? GPU() : CPU()

comm = MPI.COMM_WORLD
rank, nranks = MPI.Comm_rank(comm), MPI.Comm_size(comm)

const Nx, Ny, Nz = 64, 16, 8
const Lx, Ly, H = 640e3, 160e3, 1000.0

function build(arch; free_surface = :split, momentum_advection = WENO(order = 5), tracer_advection = WENO(order = 5),
               ytopo = Bounded, coriolis = FPlane(f = 1e-4), extend_halos = true)
    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), halo = (4, 4, 4), x = (0, Lx), y = (-Ly / 2, Ly / 2), z = (-H, 0),
                           topology = (Periodic, ytopo, Bounded))
    fs = free_surface == :split ? SplitExplicitFreeSurface(grid; substeps = 20, extend_halos) : ExplicitFreeSurface()
    model = HydrostaticFreeSurfaceModel(grid; momentum_advection, tracer_advection, coriolis, free_surface = fs,
                                        buoyancy = BuoyancyTracer(), tracers = :b, timestepper = :SplitRungeKutta3)
    set!(model, b = (x, y, z) -> 1e-4 * z + 2e-3 * tanh(y / 20e3) * exp(z / 300) +
                                 1e-5 * sin(2π * x / Lx) * exp(-(y / 20e3)^2))
    return model
end

displacement(fs) = hasproperty(fs, :displacement) ? fs.displacement : fs.η
state(m) = (u = m.velocities.u, v = m.velocities.v, w = m.velocities.w, b = m.tracers.b, η = displacement(m.free_surface))

# name, keyword arguments, Δt
variants = [
    ("base: split-explicit, WENO5, Bounded y, f-plane", (;), 300.0),
    ("tracer advection Centered(2)",                    (; tracer_advection = Centered(order = 2)), 300.0),
    ("no momentum advection",                           (; momentum_advection = nothing), 300.0),
    ("no advection at all",                             (; momentum_advection = nothing, tracer_advection = nothing), 300.0),
    ("no Coriolis",                                     (; coriolis = nothing), 300.0),
    ("Periodic y",                                      (; ytopo = Periodic), 300.0),
    ("ExplicitFreeSurface (Δt = 30 s)",                 (; free_surface = :explicit), 30.0),
    ("split-explicit, extend_halos = false",            (; extend_halos = false), 300.0),
]

rank == 0 && println("Oceananigans ", pkgversion(Oceananigans), ", ", on_gpu ? "GPU" : "CPU", ", ",
                     nranks, " ranks split in x vs 1 unsplit, one time step\n")
for (name, kw, Δt) in variants
    local ok = true
    parts = try
        md = build(Distributed(child_arch(); partition = Partition(nranks, 1, 1)); kw...)
        time_step!(md, Δt)
        [MPI.gather(Array(interior(f)), comm; root = 0) for f in state(md)]
    catch e
        ok = false; rank == 0 && @printf("%-50s ERROR (split): %s\n", name, sprint(showerror, e)[1:min(end, 150)])
        nothing
    end
    MPI.Barrier(comm)
    (ok && rank == 0) || continue
    try
        ms = build(child_arch(); kw...)
        time_step!(ms, Δt)
        worst, where, line = 0.0, "", ""
        for ((k, f), p) in zip(pairs(state(ms)), parts)
            A = Array(interior(f)); B = cat(p...; dims = 1)
            d = abs.(B .- A); s = maximum(abs, A)
            r = s > 0 ? maximum(d) / s : maximum(d)
            line *= @sprintf(" %s %.1e", k, r)
            r > worst && ((worst, where) = (r, "$k at $(Tuple(argmax(d)))"))
        end
        @printf("%-50s %s |%s\n", name, worst == 0 ? "bitwise" : "worst " * where, line)
    catch e
        @printf("%-50s ERROR (unsplit): %s\n", name, sprint(showerror, e)[1:min(end, 150)])
    end
end
rank == 0 && println("\n(i, j, k): j = $Ny is the last row before the north wall, k = $Nz the top layer; the rank boundary is after i = $(Nx ÷ nranks))")
