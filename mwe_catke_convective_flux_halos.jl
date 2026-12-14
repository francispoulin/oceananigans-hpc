# CATKE's convective flux Jᵇ on a grid split in x: the same surface-cooled, wind-driven flow on one rank and on two,
# compared after a few steps.
#
#     mpiexec -n 2 julia --project=. mwe_catke_convective_flux_halos.jl [fix | pr6184]
#
# The diffusivities κu, κc, κe are computed over the horizontal halos too (horizontally_extended_interior_kernel_parameters)
# and their halos then filled locally only. There they read the time-averaged surface buoyancy flux Jᵇ (and Jʳ) through
# the convective mixing length, but Jᵇ and Jʳ are updated over the interior only (step_closure_prognostics!, :xy) and
# their halos are never exchanged: they stay at zero. The first u face east of the seam reads κu in rank 1's halo
# column 0, computed without convection.
#
# Expected (Oceananigans 0.118.3 and main, 2026-12-14):
#   (no argument)   u differs near the surface at the seam face (global i = Nx/2 + 1) from the second step on;
#                   rank 1's Jᵇ[0, j, 1] is 0 while the one-rank Jᵇ there is positive, so its halo κu has no convection
#                   (CATKE's convective length needs Jᵇ > 0 and N² < 0: with strong stratification nothing differs)
#   fix             agrees to round-off: Jᵇ and Jʳ are exchanged before the diffusivities are computed
#   pr6184          CliMA/Oceananigans.jl#6184 ported to 0.118.3: Jᵇ (not Jʳ) exchanged after its update, on split grids
# Static z, so that the z-star pressure halos (mwe_pressure_corner_halos.jl) play no part.

using MPI
MPI.Init()

using Oceananigans
using Oceananigans.DistributedComputations: Distributed, Partition
using Oceananigans.Units
using Printf

fix = "fix" ∈ ARGS
pr6184 = "pr6184" ∈ ARGS

fix && @eval Oceananigans.TurbulenceClosures.TKEBasedVerticalDiffusivities begin
    function TurbulenceClosures.compute_closure_fields!(closure_fields, closure::FlavorOfCATKE, model; parameters = :xyz)
        fill_halo_regions!((closure_fields.Jᵇ, closure_fields.Jʳ))
        launch!(model.architecture, model.grid, parameters,
                compute_CATKE_closure_fields!,
                closure_fields, model.grid, closure, model.velocities, buoyancy_tracers(model), buoyancy_force(model))
        return nothing
    end
end

pr6184 && @eval Oceananigans.TurbulenceClosures.TKEBasedVerticalDiffusivities begin
    function TurbulenceClosures.step_closure_prognostics!(closure_fields, closure::FlavorOfCATKE, model, Δt)
        arch = model.architecture
        grid = model.grid
        tracers = buoyancy_tracers(model)
        buoyancy = buoyancy_force(model)
        top_tracer_bcs = get_top_tracer_bcs(buoyancy, tracers)
        time_step_catke_equation!(model, model.timestepper, Δt)
        u⁻, v⁻ = closure_fields.previous_velocities
        parent(u⁻) .= parent(model.velocities.u)
        parent(v⁻) .= parent(model.velocities.v)
        launch!(arch, grid, :xy, compute_average_surface_buoyancy_flux!,
                closure_fields, grid, closure, model.velocities, tracers, buoyancy, top_tracer_bcs, model.clock, Δt)
        arch isa $Distributed && fill_halo_regions!(closure_fields.Jᵇ)
        return nothing
    end
end

rank = MPI.Comm_rank(MPI.COMM_WORLD)
MPI.Comm_size(MPI.COMM_WORLD) == 2 || error("run with mpiexec -n 2")

Nx, Ny, Nz = 32, 8, 16
Lx, H = 160kilometers, 200

function convecting_model(arch)
    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), halo = (7, 7, 7), x = (0, Lx), y = (0, Lx / 4), z = (-H, 0),
                           topology = (Bounded, Periodic, Bounded))
    b_bcs = FieldBoundaryConditions(top = FluxBoundaryCondition(1e-7))     # surface cooling: convection, Jᵇ > 0
    u_bcs = FieldBoundaryConditions(top = FluxBoundaryCondition(-1e-4))    # wind stress, so that the viscosity matters
    model = HydrostaticFreeSurfaceModel(grid; tracers = :b, buoyancy = BuoyancyTracer(),     # CATKE adds e
                                        closure = CATKEVerticalDiffusivity(), momentum_advection = nothing,
                                        free_surface = SplitExplicitFreeSurface(; substeps = 10),
                                        boundary_conditions = (b = b_bcs, u = u_bcs))
    set!(model, b = (x, y, z) -> 1e-7 * z, e = 1e-6)   # weak stratification: the surface cooling makes N² < 0 in the first step
    for _ in 1:8
        time_step!(model, 10minutes)
    end
    return model
end

serial = convecting_model(CPU())          # every rank runs the same one-rank model, for comparison
split  = convecting_model(Distributed(CPU(); partition = Partition(x = 2)))

offset = rank * Nx ÷ 2                    # global i = local i + offset
u₁ = Array(interior(serial.velocities.u))
u₂ = Array(interior(split.velocities.u))
d  = abs.(u₂ .- u₁[offset+1:offset+size(u₂, 1), :, :])
diff, at = findmax(d)

for r in 0:1
    if r == rank
        @printf("CATKE%s, rank %d: max |Δu| %.2e of max |u| %.2e at global (i, j, k) = %s\n",
                fix ? " with the fix" : pr6184 ? " with #6184" : "", rank, diff, maximum(abs, u₁), string(Tuple(at) .+ (offset, 0, 0)))
        rank == 1 && @printf("  Jᵇ at the seam, global column %d: one rank %.4e, rank 1's halo %.4e\n",
                             Nx ÷ 2, serial.closure_fields.Jᵇ[Nx ÷ 2, 1, 1], split.closure_fields.Jᵇ[0, 1, 1])
        rank == 1 && @printf("  κu at the seam, global column %d, top face: one rank %.4e, rank 1's halo %.4e\n",
                             Nx ÷ 2, serial.closure_fields.κu[Nx ÷ 2, 1, Nz], split.closure_fields.κu[0, 1, Nz])
    end
    MPI.Barrier(MPI.COMM_WORLD)
end
