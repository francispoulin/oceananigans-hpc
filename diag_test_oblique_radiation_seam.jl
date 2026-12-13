# Why the new testset (oblique radiation where a rank boundary meets an open side) fails on Oceananigans main while
# mwe_oblique_radiation_split.jl agrees bit for bit there. The testset's setup, one change at a time; for each case the
# largest |distributed − serial| of u, v and η on every rank, and where (local i, j, k).
#
#     cd Oceananigans_test_pr
#     mpiexec -n 4 --bind-to none julia --project=test <path>/diag_test_oblique_radiation_seam.jl

using MPI
MPI.Init()

using Oceananigans
using Oceananigans.Architectures: cpu_architecture, on_architecture
using Oceananigans.BoundaryConditions: ObliqueRadiation, GravityWaveRadiationBoundaryCondition
using Oceananigans.DistributedComputations: partition, reconstruct_global_grid
using Printf

comm = MPI.COMM_WORLD
rank = MPI.Comm_rank(comm)

# As in the testset; each case changes one setting
const test_settings = (partition = Partition(4), timestepper = :SplitRungeKutta3, halo = (4, 4, 3), Nz = 2,
                       substeps = 10, extend_halos = true, steps = 10, mutable_z = true, advection = WENO())

const cases = (("as the test, SRK3",                         (;)),
               ("as the test, QAB2",                         (timestepper = :QuasiAdamsBashforth2,)),
               ("1 step",                                    (steps = 1,)),
               ("4 substeps (halo extended to 6, not capped)", (substeps = 4,)),
               ("extend_halos = false",                      (extend_halos = false,)),
               ("halo 7",                                    (halo = (7, 7, 7),)),
               ("Nz = 4",                                    (Nz = 4,)),
               ("Partition(2, 2)",                           (partition = Partition(2, 2),)),
               ("halo 7, QAB2",                              (halo = (7, 7, 7), timestepper = :QuasiAdamsBashforth2)),
               ("halo 7, Partition(2, 2)",                   (halo = (7, 7, 7), partition = Partition(2, 2))),
               ("halo 7, Partition(2, 2), QAB2",             (halo = (7, 7, 7), partition = Partition(2, 2), timestepper = :QuasiAdamsBashforth2)),
               ("static z",                                  (mutable_z = false,)),
               ("no momentum advection",                     (advection = nothing,)),
               ("halo 5",                                    (halo = (5, 5, 3),)))

# `mpiexec ... diag_test_oblique_radiation_seam.jl "halo 7"`: only the cases whose name contains the argument
selected = isempty(ARGS) ? cases : filter(c -> occursin(first(ARGS), first(c)), cases)

function build(grid, s)
    radiation() = ObliqueRadiation(inflow_timescale = 1.0, outflow_timescale = 100.0)
    u_bcs = FieldBoundaryConditions(south = ValueBoundaryCondition(0; scheme = radiation()),
                                    north = ValueBoundaryCondition(0; scheme = radiation()))
    v_bcs = FieldBoundaryConditions(south = NormalFlowBoundaryCondition(0; scheme = radiation()),
                                    north = NormalFlowBoundaryCondition(0; scheme = radiation()))
    V_bcs = FieldBoundaryConditions(grid, (Center(), Face(), nothing);
                                    south = GravityWaveRadiationBoundaryCondition((0.0, 0.0)),
                                    north = GravityWaveRadiationBoundaryCondition((0.0, 0.0)))
    free_surface = SplitExplicitFreeSurface(grid; substeps = s.substeps, extend_halos = s.extend_halos)
    vertical = s.mutable_z ? (; vertical_coordinate = ZStarCoordinate()) : (;)
    model = HydrostaticFreeSurfaceModel(grid; free_surface, timestepper = s.timestepper, vertical...,
                                        coriolis = FPlane(f = 10),
                                        boundary_conditions = (u = u_bcs, v = v_bcs, V = V_bcs),
                                        momentum_advection = s.advection, buoyancy = nothing, tracers = ())
    ψ(x, y) = 0.01 * exp(-((x - 0.5)^2 + (y - 0.15)^2) / 0.01)
    set!(model, u = (x, y, z) ->  2 * (y - 0.15) / 0.01 * ψ(x, y),
                v = (x, y, z) -> -2 * (x - 0.5)  / 0.01 * ψ(x, y))
    for _ in 1:s.steps
        time_step!(model, 5e-3)
    end
    return model
end

for (name, changes) in selected
    s = merge(test_settings, changes)
    arch = Distributed(CPU(); synchronized_communication = false, partition = s.partition)
    cpu_arch = cpu_architecture(arch)
    grid = RectilinearGrid(arch, size = (40, 20, s.Nz), x = (0, 1), y = (0, 1),
                           z = s.mutable_z ? MutableVerticalDiscretization(range(-1, 0, length = s.Nz + 1)) : (-1, 0),
                           halo = s.halo, topology = (Bounded, Open, Bounded))
    mp = build(grid, s)
    ms = build(reconstruct_global_grid(grid), s)

    line = "rank $rank:"
    for (field, p, g) in ((:u, mp.velocities.u, ms.velocities.u), (:v, mp.velocities.v, ms.velocities.v),
                          (:η, mp.free_surface.displacement, ms.free_surface.displacement))
        a = interior(on_architecture(cpu_arch, p))
        b = partition(interior(on_architecture(CPU(), g)), cpu_arch, size(a))
        d, where = findmax(abs.(a .- b))
        line *= @sprintf("  %s %.1e of %.1e at %s", field, d, maximum(abs, b), string(Tuple(where)))
    end
    lines = MPI.gather(line, comm; root = 0)
    if rank == 0
        println("== ", name)
        foreach(println, lines)
    end
end
