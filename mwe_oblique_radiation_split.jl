# Open boundaries on a grid split in x: the same flow on one rank and on two, compared along the open sides and the seam.
# An eddy sits on the south open side, centred on the seam between the two ranks; it starts out of balance, so it also
# sends gravity waves through the open sides.
#
#     mpiexec -n 2 julia --project=. mwe_oblique_radiation_split.jl [case ...]
#
# Cases (default: split and the four that each change one thing from it):
#   explicit         oblique radiation on u and v, explicit free surface, halo 4, static z (agrees to round-off)
#   split            as NumericalEarth's nested ocean in PanArctic: split-explicit free surface, Flather on V, Chapman on
#                    η, SplitRungeKutta3, z-star (mutable z), halo 7, 10 substeps, oblique radiation on u and v.
#                    Differs at the seam on the south row (2026-12-12).
#   split_capped     40 substeps: the extended halos are capped at the local width 16 (differs as split does)
#   split_qab2       QuasiAdamsBashforth2 and static z
#   split_noextend   extend_halos = false: halos exchanged between the ranks at every substep, none filled locally
#   split_normal     NormalRadiation on v and nothing on u, instead of oblique radiation on both (as Oceananigans' own
#                    test of open sides on split grids, test/mpi/split_explicit_boundaries.jl)
#   split_noflather  no Flather on V (and so no Chapman on η)
#
# Rank 0 first runs each case alone (CPU()), then both ranks run it split (Partition(x = 2)); rank 0 gathers the split
# fields and prints the largest differences after the first step and after the last: where they are, on the south and
# north rows, near the seam and inside. On one rank and on two the results should agree to round-off.

using MPI
MPI.Init()

using Oceananigans
using Oceananigans.BoundaryConditions: ObliqueRadiation, NormalRadiation, GravityWaveRadiationBoundaryCondition
using Oceananigans.DistributedComputations: Distributed, Partition
using Oceananigans.Grids: Open, TwoSided
using Oceananigans.Units
using Printf

comm = MPI.COMM_WORLD
rank = MPI.Comm_rank(comm)
MPI.Comm_size(comm) == 2 || error("run with mpiexec -n 2")

# Each case changes the settings of `split`
const split_settings = (free_surface = :split, substeps = 10, timestepper = :SplitRungeKutta3, mutable_z = true, halo = 7,
                        extend_halos = true, velocity_scheme = :oblique, flather = true)

const case_changes = Dict("explicit"        => (free_surface = :explicit, timestepper = :QuasiAdamsBashforth2,
                                                mutable_z = false, halo = 4, flather = false),
                          "split"           => (;),
                          "split_capped"    => (substeps = 40,),
                          "split_qab2"      => (timestepper = :QuasiAdamsBashforth2, mutable_z = false),
                          "split_noextend"  => (extend_halos = false,),
                          "split_normal"    => (velocity_scheme = :normal,),
                          "split_noflather" => (flather = false,))

default_cases = ("split", "split_qab2", "split_noextend", "split_normal", "split_noflather")
cases = isempty(ARGS) ? default_cases : Tuple(ARGS)
all(∈(keys(case_changes)), cases) || error("cases: $(join(sort(collect(keys(case_changes))), ", "))")

Nx, Ny, Nz = 32, 16, 4
Lx, Ly, H = 320kilometers, 160kilometers, 1000
g = 0.1                  # reduced gravity: gravity waves at 10 m/s
checkpoints = (1, 60)    # steps after which the fields are compared

oblique() = ObliqueRadiation(inflow_timescale = 1hour, outflow_timescale = 10days)
normal()  = NormalRadiation(outflow_timescale = 10days)

function velocity_boundary_conditions(s)
    if s.velocity_scheme == :oblique
        return (u = FieldBoundaryConditions(south = ValueBoundaryCondition(0.0; scheme = oblique()),
                                            north = ValueBoundaryCondition(0.0; scheme = oblique())),
                v = FieldBoundaryConditions(south = NormalFlowBoundaryCondition(0.0; scheme = oblique()),
                                            north = NormalFlowBoundaryCondition(0.0; scheme = oblique())))
    else
        return (v = FieldBoundaryConditions(south = NormalFlowBoundaryCondition(0.0; scheme = normal()),
                                            north = NormalFlowBoundaryCondition(0.0; scheme = normal())),)
    end
end

function free_surface_setup(s, grid)
    s.free_surface == :explicit && return ExplicitFreeSurface(gravitational_acceleration = g), (;)
    free_surface = SplitExplicitFreeSurface(; substeps = s.substeps, extend_halos = s.extend_halos, gravitational_acceleration = g)
    s.flather || return free_surface, (;)
    # Flather on the barotropic transport; Chapman on η is added by the model (its companion)
    flather() = GravityWaveRadiationBoundaryCondition((0.0, 0.0); gravitational_acceleration = g)
    V = FieldBoundaryConditions(grid, (Center(), Face(), nothing); south = flather(), north = flather())
    return free_surface, (; V)
end

function eddy_run(arch, case)
    s = merge(split_settings, case_changes[case])
    z = s.mutable_z ? MutableVerticalDiscretization(range(-H, 0, length = Nz + 1)) : (-H, 0)
    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), halo = (s.halo, s.halo, s.halo), x = (0, Lx), y = (0, Ly), z,
                           topology = (Bounded, TwoSided{Open, Open}, Bounded))   # open south and north sides, as NumericalEarth makes them

    free_surface, barotropic_bcs = free_surface_setup(s, grid)
    boundary_conditions = merge(velocity_boundary_conditions(s), barotropic_bcs)
    vertical = s.mutable_z ? (; vertical_coordinate = ZStarCoordinate()) : (;)

    model = HydrostaticFreeSurfaceModel(grid; boundary_conditions, free_surface, coriolis = FPlane(f = 1e-4),
                                        momentum_advection = WENO(), tracers = (), buoyancy = nothing,
                                        timestepper = s.timestepper, vertical...)

    # An eddy centred on the seam (x = Lx/2), 30 km from the south open side
    U, L, x₀, y₀ = 0.5, 30kilometers, Lx / 2, 30kilometers
    uᵢ(x, y, z) = 2U * (y - y₀) / L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    vᵢ(x, y, z) = -2U * (x - x₀) / L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    set!(model, u = uᵢ, v = vᵢ)

    fields = (u = model.velocities.u, v = model.velocities.v, η = model.free_surface.displacement)
    s.free_surface == :split && (fields = merge(fields, (V = model.free_surface.barotropic_velocities.V,)))

    snapshots = []
    for step in 1:maximum(checkpoints)
        time_step!(model, 60)
        step ∈ checkpoints && push!(snapshots, map(f -> Array(interior(f)), fields))
    end
    return snapshots
end

# Put the two ranks' pieces back together along x on rank 0
function gather_x(piece)
    widths = MPI.Gather(Int32(size(piece, 1)), comm; root = 0)
    counts = MPI.Gather(Int32(length(piece)), comm; root = 0)
    received = rank == 0 ? MPI.VBuffer(similar(vec(piece), sum(counts)), counts) : nothing
    MPI.Gatherv!(vec(piece), received, comm; root = 0)
    rank == 0 || return nothing
    data, offsets = received.data, cumsum([0; Int.(counts)])
    parts = [reshape(data[offsets[r]+1:offsets[r+1]], Int(widths[r]), size(piece, 2), size(piece, 3)) for r in 1:2]
    return cat(parts...; dims = 1)
end

seam = Nx ÷ 2 - 3 : Nx ÷ 2 + 4   # columns within 4 of the seam (x faces 16/17)

function report(name, a, b)
    size(a) == size(b) || return println("    $name: sizes differ, $(size(a)) and $(size(b))")
    d = abs.(a .- b)
    diff, where = findmax(d)
    nj = size(d, 2)
    @printf("    %s: max |diff| %.2e of max |%s| %.2e at (i, j, k) = %s; south row %.2e, north row %.2e, near seam %.2e, inside %.2e\n",
            name, diff, name, maximum(abs, a), string(Tuple(where)), maximum(d[:, 1, :]), maximum(d[:, nj, :]),
            maximum(d[seam, :, :]), maximum(d[:, 3:nj-2, :]))
end

for case in cases
    serial = rank == 0 ? eddy_run(CPU(), case) : nothing
    MPI.Barrier(comm)
    split_snapshots = eddy_run(Distributed(CPU(); partition = Partition(x = 2)), case)

    for (n, step) in enumerate(checkpoints)
        pieces = map(gather_x, split_snapshots[n])
        if rank == 0
            n == 1 && @printf("%s: max |v| on the south row %.2e (the open side is active if this is not small)\n",
                              case, maximum(abs, serial[n].v[:, 1, :]))
            println("  after step $step")
            foreach(name -> report(name, serial[n][name], pieces[name]), keys(serial[n]))
        end
    end
    MPI.Barrier(comm)
end
