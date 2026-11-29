# SplitExplicitFreeSurface on a grid split across 2 ranks vs the same grid unsplit, one time step:
# bitwise identical in 0.117.2, different in 0.118.x unless extend_halos = false.
#   mpiexec -n 2 julia --project mwe_issue_6362.jl
using MPI; MPI.Init()
using Oceananigans, Printf

rank, nranks = MPI.Comm_rank(MPI.COMM_WORLD), MPI.Comm_size(MPI.COMM_WORLD)
rank == 0 && println("Oceananigans ", pkgversion(Oceananigans), ", ", nranks, " ranks")

function one_step(arch; ytopo = Bounded, extend_halos = true)
    grid = RectilinearGrid(arch; size = (64, 16, 8), halo = (4, 4, 4), x = (0, 640e3), y = (-80e3, 80e3), z = (-1000, 0),
                           topology = (Periodic, ytopo, Bounded))
    model = HydrostaticFreeSurfaceModel(grid; momentum_advection = WENO(order = 5), tracer_advection = WENO(order = 5),
                                        buoyancy = BuoyancyTracer(), tracers = :b, coriolis = FPlane(f = 1e-4),
                                        free_surface = SplitExplicitFreeSurface(grid; substeps = 20, extend_halos),
                                        timestepper = :SplitRungeKutta3)
    set!(model, b = (x, y, z) -> 1e-4z + 2e-3 * tanh(y / 20e3) * exp(z / 300) + 1e-5 * sin(2π * x / 640e3) * exp(-(y / 20e3)^2))
    time_step!(model, 300.0)
    return Array(interior(model.velocities.w))
end

for (name, kw) in (("Bounded y", (;)), ("Bounded y, extend_halos = false", (; extend_halos = false)), ("Periodic y", (; ytopo = Periodic)))
    parts = MPI.gather(one_step(Distributed(CPU(); partition = Partition(nranks, 1, 1)); kw...), MPI.COMM_WORLD; root = 0)
    if rank == 0
        w1 = one_step(CPU(); kw...); wN = cat(parts...; dims = 1)
        d = abs.(wN .- w1)
        @printf("%-34s max |w_split - w_unsplit| / max |w| = %.1e at %s\n", name, maximum(d) / maximum(abs, w1), Tuple(argmax(d)))
    end
end
