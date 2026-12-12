# Open boundaries on a grid split in x: the same flow on one rank and on two, compared along the open sides and the seam.
# An eddy sits on the south open side, centred on the seam between the two ranks; it starts out of balance, so it also
# sends gravity waves through the open sides.
#
#     mpiexec -n 2 julia --project=. mwe_oblique_radiation_split.jl [case ...]
#
# Cases (default: all three, one after the other):
#   explicit      oblique radiation on u and v, explicit free surface (the first version: agreed to round-off)
#   split         as NumericalEarth's nested ocean in PanArctic: split-explicit free surface, Flather on V, Chapman on η,
#                 SplitRungeKutta3, z-star (mutable z), halo 7, 10 substeps (halos extended to 12, within the local width 16)
#   split_capped  the same with 40 substeps: the extended halos are capped at the local width 16, so the ranks exchange
#                 halos during the substeps (as on the 100 km PanArctic grid split in two)
#
# Rank 0 first runs each case alone (CPU()), then both ranks run it split (Partition(x = 2)); rank 0 gathers the split
# fields and prints the largest differences: where they are, on the south and north rows, near the seam and inside.
# On one rank and on two the results should agree to round-off.

using MPI
MPI.Init()

using Oceananigans
using Oceananigans.BoundaryConditions: ObliqueRadiation, GravityWaveRadiationBoundaryCondition
using Oceananigans.DistributedComputations: Distributed, Partition
using Oceananigans.Grids: Open, TwoSided
using Oceananigans.Units
using Printf

comm = MPI.COMM_WORLD
rank = MPI.Comm_rank(comm)
MPI.Comm_size(comm) == 2 || error("run with mpiexec -n 2")

const all_cases = ("explicit", "split", "split_capped")
cases = isempty(ARGS) ? all_cases : Tuple(ARGS)
all(∈(all_cases), cases) || error("cases: $(join(all_cases, ", "))")

Nx, Ny, Nz = 32, 16, 4
Lx, Ly, H = 320kilometers, 160kilometers, 1000
g = 0.1   # reduced gravity: gravity waves at 10 m/s

radiation() = ObliqueRadiation(inflow_timescale = 1hour, outflow_timescale = 10days)

function free_surface_setup(case, grid)
    case == "explicit" && return ExplicitFreeSurface(gravitational_acceleration = g), (;)
    substeps = case == "split" ? 10 : 40
    flather() = GravityWaveRadiationBoundaryCondition((0.0, 0.0); gravitational_acceleration = g)
    # Flather on the barotropic transport; Chapman on η is added by the model (its companion)
    V = FieldBoundaryConditions(grid, (Center(), Face(), nothing); south = flather(), north = flather())
    return SplitExplicitFreeSurface(; substeps, gravitational_acceleration = g), (; V)
end

# As in PanArctic (split cases): halo 7, mutable z (z-star), SplitRungeKutta3
grid_settings(case) = case == "explicit" ? (halo = (4, 4, 4), z = (-H, 0)) :
                                           (halo = (7, 7, 7), z = MutableVerticalDiscretization(range(-H, 0, length = Nz + 1)))

model_settings(case) = case == "explicit" ? (;) : (timestepper = :SplitRungeKutta3, vertical_coordinate = ZStarCoordinate())

function eddy_run(arch, case; steps = 60)
    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), x = (0, Lx), y = (0, Ly), grid_settings(case)...,
                           topology = (Bounded, TwoSided{Open, Open}, Bounded))   # open south and north sides, as NumericalEarth makes them

    free_surface, barotropic_bcs = free_surface_setup(case, grid)

    velocity_bcs = (u = FieldBoundaryConditions(south = ValueBoundaryCondition(0.0; scheme = radiation()),
                                                north = ValueBoundaryCondition(0.0; scheme = radiation())),
                    v = FieldBoundaryConditions(south = NormalFlowBoundaryCondition(0.0; scheme = radiation()),
                                                north = NormalFlowBoundaryCondition(0.0; scheme = radiation())))
    boundary_conditions = merge(velocity_bcs, barotropic_bcs)

    model = HydrostaticFreeSurfaceModel(grid; boundary_conditions, free_surface, coriolis = FPlane(f = 1e-4),
                                        momentum_advection = WENO(), tracers = (), buoyancy = nothing,
                                        model_settings(case)...)

    # An eddy centred on the seam (x = Lx/2), 30 km from the south open side
    U, L, x₀, y₀ = 0.5, 30kilometers, Lx / 2, 30kilometers
    uᵢ(x, y, z) = 2U * (y - y₀) / L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    vᵢ(x, y, z) = -2U * (x - x₀) / L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    set!(model, u = uᵢ, v = vᵢ)

    for _ in 1:steps
        time_step!(model, 60)
    end

    fields = (u = model.velocities.u, v = model.velocities.v, η = model.free_surface.displacement)
    case == "explicit" || (fields = merge(fields, (V = model.free_surface.barotropic_velocities.V,)))
    return map(f -> Array(interior(f)), fields)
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
    size(a) == size(b) || return println("  $name: sizes differ, $(size(a)) and $(size(b))")
    d = abs.(a .- b)
    diff, where = findmax(d)
    nj = size(d, 2)
    inside = d[:, 3:nj-2, :]
    @printf("  %s: max |diff| %.2e of max |%s| %.2e at (i, j, k) = %s; south row %.2e, north row %.2e, near seam %.2e, inside %.2e\n",
            name, diff, name, maximum(abs, a), string(Tuple(where)), maximum(d[:, 1, :]), maximum(d[:, nj, :]),
            maximum(d[seam, :, :]), maximum(inside))
end

for case in cases
    serial = rank == 0 ? eddy_run(CPU(), case) : nothing
    MPI.Barrier(comm)
    pieces = map(gather_x, eddy_run(Distributed(CPU(); partition = Partition(x = 2)), case))

    if rank == 0
        @printf("%s: max |v| on the south row %.2e (the open side is active if this is not small)\n",
                case, maximum(abs, serial.v[:, 1, :]))
        foreach(name -> report(name, serial[name], pieces[name]), keys(serial))
    end
    MPI.Barrier(comm)
end
