# Oblique-radiation open boundaries on a grid split in x: the same flow on one rank and on two, compared along the open
# sides. An eddy sits on the south open side, centred on the seam between the two ranks.
#
#     mpiexec -n 2 julia --project=. mwe_oblique_radiation_split.jl
#
# Rank 0 first runs the flow alone (CPU()), then both ranks run it split (Partition(x = 2)); rank 0 gathers the split
# velocities and prints the largest differences, and where they are. On one rank and on two the results should agree
# to round-off.

using MPI
MPI.Init()

using Oceananigans
using Oceananigans.BoundaryConditions: ObliqueRadiation
using Oceananigans.DistributedComputations: Distributed, Partition
using Oceananigans.Grids: Open, TwoSided
using Oceananigans.Units
using Printf

comm = MPI.COMM_WORLD
rank = MPI.Comm_rank(comm)
MPI.Comm_size(comm) == 2 || error("run with mpiexec -n 2")

Nx, Ny, Nz = 32, 16, 4
Lx, Ly, H = 320kilometers, 160kilometers, 1000

radiation() = ObliqueRadiation(inflow_timescale = 1hour, outflow_timescale = 10days)

function eddy_run(arch; steps = 60)
    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), halo = (4, 4, 4), x = (0, Lx), y = (0, Ly), z = (-H, 0),
                           topology = (Bounded, TwoSided{Open, Open}, Bounded))   # open south and north sides, as NumericalEarth makes them

    boundary_conditions = (u = FieldBoundaryConditions(south = ValueBoundaryCondition(0.0; scheme = radiation()),
                                                       north = ValueBoundaryCondition(0.0; scheme = radiation())),
                           v = FieldBoundaryConditions(south = NormalFlowBoundaryCondition(0.0; scheme = radiation()),
                                                       north = NormalFlowBoundaryCondition(0.0; scheme = radiation())))

    model = HydrostaticFreeSurfaceModel(grid; boundary_conditions, coriolis = FPlane(f = 1e-4),
                                        momentum_advection = WENO(), tracers = (), buoyancy = nothing,
                                        free_surface = ExplicitFreeSurface(gravitational_acceleration = 0.1))

    # An eddy centred on the seam (x = Lx/2), 30 km from the south open side
    U, L, x₀, y₀ = 0.5, 30kilometers, Lx / 2, 30kilometers
    ψ(x, y) = U * L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    uᵢ(x, y, z) = 2U * (y - y₀) / L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    vᵢ(x, y, z) = -2U * (x - x₀) / L * exp(-((x - x₀)^2 + (y - y₀)^2) / L^2)
    set!(model, u = uᵢ, v = vᵢ)

    for _ in 1:steps
        time_step!(model, 60)
    end

    return Array(interior(model.velocities.u)), Array(interior(model.velocities.v))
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

serial = rank == 0 ? eddy_run(CPU()) : nothing
MPI.Barrier(comm)

u, v = eddy_run(Distributed(CPU(); partition = Partition(x = 2)))
u, v = gather_x(u), gather_x(v)

if rank == 0
    for (name, a, b) in (("u", serial[1], u), ("v", serial[2], v))
        size(a) == size(b) || (println("$name: sizes differ, $(size(a)) and $(size(b))"); continue)
        d = abs.(a .- b)
        diff, where = findmax(d)
        @printf("%s: max |diff| %.3e of max |%s| %.3e at (i, j, k) = %s; south row (j = 1) %.3e, interior (j = 3:end-2) %.3e\n",
                name, diff, name, maximum(abs, a), string(Tuple(where)), maximum(d[:, 1, :]), maximum(d[:, 3:end-2, :]))
    end
end
