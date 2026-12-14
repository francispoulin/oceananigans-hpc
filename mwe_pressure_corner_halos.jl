# Hydrostatic pressure in the halo corners on a grid split in x, with z-star: the same stratified flow on one rank
# and on two, compared after a few steps.
#
#     mpiexec -n 2 julia --project=. mwe_pressure_corner_halos.jl [static] [fix | pr6291]
#
# pHY′ is computed over the horizontal halos too and its halos are then filled locally only; the bottom/top fill covers
# the interior columns only, so pHY′[0, j, 0] (an x-halo column, below the bottom) is never set on rank 1. With z-star,
# ∂xᶠᶜᶜ(pHY′) at the first u face east of the seam has a chain-rule term that reads ∂z pHY′ there for k = 1.
#
# Expected (Oceananigans 0.118.3 and main, 2026-12-14):
#   z-star          u differs at the seam face (global i = Nx/2 + 1), largest at k = 1; rank 1's pHY′[0, j, 0] is 0
#   static          agrees to round-off (no chain-rule term)
#   fix             agrees to round-off: the pressure kernel also sets the first halo below the bottom and above the top
#                   of every column it computes, as pHY′'s default (flux) boundary condition fills them
#   pr6291          CliMA/Oceananigans.jl#6291 ported to 0.118.3: the bottom/top halo fill launched over the columns
#                   the pressure is computed on; agrees to round-off as fix

using MPI
MPI.Init()

using Oceananigans
using Oceananigans.DistributedComputations: Distributed, Partition
using Oceananigans.Units
using Printf

zstar = "static" ∉ ARGS
fix   = "fix" ∈ ARGS
pr6291 = "pr6291" ∈ ARGS

fix && @eval Oceananigans.Models.NonhydrostaticModels begin
    @kernel function _update_hydrostatic_pressure!(pHY′, grid, buoyancy, C)
        i, j = @index(Global, NTuple)
        pᵏ = - z_dot_g_bᶜᶜᶜ(i, j, grid.Nz, grid, buoyancy, C) * Δzᶜᶜᶜ(i, j, grid.Nz, grid) / 2
        @inbounds pHY′[i, j, grid.Nz] = pᵏ
        @inbounds pHY′[i, j, grid.Nz+1] = pᵏ
        for k in grid.Nz-1 : -1 : 1
            pᵏ -= z_dot_g_bᶜᶜᶠ(i, j, k+1, grid, buoyancy, C) * Δzᶜᶜᶠ(i, j, k+1, grid)
            @inbounds pHY′[i, j, k] = pᵏ
        end
        @inbounds pHY′[i, j, 0] = pᵏ
    end
end

using Oceananigans.BoundaryConditions: _fill_bottom_and_top_halo!
using Oceananigans.Fields: instantiated_location

pr6291 && @eval Oceananigans.Models.NonhydrostaticModels begin
    function update_hydrostatic_pressure!(pHY′, arch, grid, buoyancy, tracers; parameters = surface_kernel_parameters(grid))
        launch!(arch, grid, parameters, _update_hydrostatic_pressure!, pHY′, grid, buoyancy, tracers)
        bcs = pHY′.boundary_conditions
        launch!(arch, grid, parameters, $(_fill_bottom_and_top_halo!), pHY′, bcs.bottom, bcs.top, $(instantiated_location)(pHY′), grid, ())
        return nothing
    end
end

rank = MPI.Comm_rank(MPI.COMM_WORLD)
MPI.Comm_size(MPI.COMM_WORLD) == 2 || error("run with mpiexec -n 2")

Nx, Ny, Nz = 32, 8, 8
Lx, H = 160kilometers, 1000

function stratified_model(arch)
    z = zstar ? MutableVerticalDiscretization(range(-H, 0, length = Nz + 1)) : (-H, 0)
    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), halo = (7, 7, 7), x = (0, Lx), y = (0, Lx / 4), z,
                           topology = (Bounded, Periodic, Bounded))
    vertical = zstar ? (; vertical_coordinate = ZStarCoordinate()) : (;)
    model = HydrostaticFreeSurfaceModel(grid; tracers = :b, buoyancy = BuoyancyTracer(), momentum_advection = nothing,
                                        free_surface = SplitExplicitFreeSurface(; substeps = 20),
                                        timestepper = :SplitRungeKutta3, vertical...)
    # stratified, with a buoyancy bump west of the seam: η then slopes across the seam, so z-star's grid slope there is not zero
    set!(model, b = (x, y, z) -> 1e-2 * (1 + z / H) + 1e-3 * exp(-(x - 0.4Lx)^2 / (Lx / 8)^2))   # off the seam: a bump centred on it keeps ∂x z = 0 there
    for _ in 1:10                            # √(gH) ≈ 100 m/s: 1-minute steps and 20 substeps keep the barotropic CFL ≈ 0.1
        time_step!(model, 1minute)
    end
    return model
end

serial = stratified_model(CPU())          # every rank runs the same one-rank model, for comparison
split  = stratified_model(Distributed(CPU(); partition = Partition(x = 2)))

offset = rank * Nx ÷ 2                    # global i = local i + offset
u₁ = Array(interior(serial.velocities.u))
u₂ = Array(interior(split.velocities.u))
d  = abs.(u₂ .- u₁[offset+1:offset+size(u₂, 1), :, :])
diff, at = findmax(d)

for r in 0:1
    if r == rank
        @printf("%s%s, rank %d: max |Δu| %.2e of max |u| %.2e at global (i, j, k) = %s; at k = 1 %.2e, k = Nz %.2e, other k %.2e\n",
                zstar ? "z-star" : "static z", fix ? " with the fix" : pr6291 ? " with #6291" : "", rank, diff, maximum(abs, u₁),
                string(Tuple(at) .+ (offset, 0, 0)), maximum(d[:, :, 1]), maximum(d[:, :, Nz]), maximum(d[:, :, 2:Nz-1]))
        rank == 1 && @printf("  pHY′ below the bottom at the seam, global column %d: one rank %.4e, rank 1's halo %.4e\n",
                             Nx ÷ 2, serial.pressure.pHY′[Nx ÷ 2, 1, 0], split.pressure.pHY′[0, 1, 0])
    end
    MPI.Barrier(MPI.COMM_WORLD)
end
