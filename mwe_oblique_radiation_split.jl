# Open boundaries on a grid split in x: the same flow on one rank and on two, compared along the open sides and the seam.
# An eddy sits on the south open side, centred on the seam between the two ranks; it starts out of balance, so it also
# sends gravity waves through the open sides.
#
#     mpiexec -n 2 julia --project=. mwe_oblique_radiation_split.jl [fix] [case ...]
#     mpiexec -n 2 julia --project=. mwe_oblique_radiation_split.jl [fix] halos [case]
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
#   split_noflather  no Flather on V (and so no Chapman on η); crashes, not in the default set
#
# `halos [case]` (default case split_qab2, whose first step agrees exactly): after steps 1 and 2, every value each rank
# stores near the seam (global columns 13 to 20), halos included, in u, v, η, U, V and the filtered η̅, U̅, V̅, Ũ, Ṽ, is
# compared with the run on one rank at the same global (i, j, k). Wrong halo values that the next step reads show here
# before the interior differs.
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

using Oceananigans.Models.HydrostaticFreeSurfaceModels: HydrostaticFreeSurfaceModels, radiating_boundary_split_explicit_corrector!
using Oceananigans.BoundaryConditions: fill_halo_regions!

# `fix` (with any other arguments): the candidate fix. After a step the radiation schemes step the boundary-normal
# velocity on the open sides over the connected halo too, but the barotropic correction of those boundary columns
# (radiating_boundary_split_explicit_corrector!) covers the rank's own columns only. The halo copies of the boundary
# columns are left stepped but uncorrected, and the next step reads them at the seam. Here the halos of u and v are
# exchanged after the correction, so they hold the owners' corrected columns.
fix = "fix" ∈ ARGS
args = filter(!=("fix"), ARGS)

fix && @eval function HydrostaticFreeSurfaceModels.correct_radiating_boundary_columns!(model, free_surface::SplitExplicitFreeSurface)
    u, v, _ = model.velocities
    radiating_boundary_split_explicit_corrector!(u, v, free_surface)
    fill_halo_regions!((u, v), model.clock, fields(model))
    return nothing
end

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

default_cases = ("split", "split_qab2", "split_noextend", "split_normal")   # split_noflather crashes (no V condition on the open sides)
halo_mode = !isempty(args) && first(args) == "halos"   # `halos [case]`: compare every stored value, halos included
cases = halo_mode ? (length(args) > 1 ? (args[2],) : ("split_qab2",)) : isempty(args) ? default_cases : Tuple(args)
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

function eddy_model(arch, case)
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
    return model, s
end

function eddy_run(arch, case)
    model, s = eddy_model(arch, case)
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

#####
##### `halos` mode
#####

stored_fields(model) = merge((u = model.velocities.u, v = model.velocities.v, η = model.free_surface.displacement),
                              model.free_surface.barotropic_velocities, model.free_surface.filtered_state)

# Each field's whole array with its first indices (the halos differ between ranks: extended in x on two ranks)
stored_arrays(model) = map(f -> (Array(parent(f.data)), first.(axes(f.data))), stored_fields(model))

const columns = 13:20   # global columns near the seam (x faces 16/17), halos of either rank included

function compare_stored(serial, received, step)
    println("  after step $step: values differing from the run on one rank by more than 1e-12 of the field's maximum")
    for name in keys(serial)
        a, a₀ = serial[name]
        scale = max(maximum(abs, a), eps())
        found = Tuple{Float64, String}[]
        for (r, ranked) in enumerate(received)
            b, b₀ = ranked[name]
            offset = 16 * (r - 1)   # global i = local i + offset
            for I in CartesianIndices(b)
                il, jl, kl = Tuple(I) .+ b₀ .- 1           # the rank's (i, j, k)
                ig = il + offset
                ig ∈ columns || continue
                Ia = (ig, jl, kl) .- a₀ .+ 1
                all(1 .≤ Ia .≤ size(a)) || continue
                d = abs(b[I] - a[Ia...])
                d > 1e-12 * scale || continue
                interior = 1 ≤ il ≤ 16 + (r == 2 && name in (:u, :U, :U̅, :Ũ) ? 1 : 0) && 1 ≤ jl ≤ Ny
                push!(found, (d, @sprintf("rank %d local (%d, %d, %d) = global (%d, %d, %d) %s: %.2e",
                                          r - 1, il, jl, kl, ig, jl, kl, interior ? "interior" : "halo", d / scale)))
            end
        end
        isempty(found) && (println("    $name: none"); continue)
        sort!(found; by = first, rev = true)
        println("    $name: $(length(found)) values; largest (relative):")
        foreach(f -> println("      ", f[2]), found[1:min(8, end)])
    end
end

if halo_mode
    case = only(cases)
    serial_model = rank == 0 ? first(eddy_model(CPU(), case)) : nothing
    MPI.Barrier(comm)
    split_model, _ = eddy_model(Distributed(CPU(); partition = Partition(x = 2)), case)
    rank == 0 && println("$case, halos" * (fix ? ", with the fix" : ""))
    for step in 1:2
        rank == 0 && time_step!(serial_model, 60)
        time_step!(split_model, 60)
        mine = stored_arrays(split_model)
        if rank == 0
            compare_stored(stored_arrays(serial_model), [mine, MPI.recv(comm; source = 1)], step)
        else
            MPI.send(mine, comm; dest = 0)
        end
        MPI.Barrier(comm)
    end
    exit()
end

for case in cases
    serial = rank == 0 ? eddy_run(CPU(), case) : nothing
    MPI.Barrier(comm)
    split_snapshots = eddy_run(Distributed(CPU(); partition = Partition(x = 2)), case)

    for (n, step) in enumerate(checkpoints)
        pieces = map(gather_x, split_snapshots[n])
        if rank == 0
            n == 1 && @printf("%s%s: max |v| on the south row %.2e (the open side is active if this is not small)\n",
                              case, fix ? " (with the fix)" : "", maximum(abs, serial[n].v[:, 1, :]))
            println("  after step $step")
            foreach(name -> report(name, serial[n][name], pieces[name]), keys(serial[n]))
        end
    end
    MPI.Barrier(comm)
end
