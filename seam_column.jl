# One global column of saved fields ([test] halo_steps) on 1 GPU and on every rank that holds it (owner or halo copy),
# row by row, printing only the rows where they differ.
#
#     julia --project=. seam_column.jl output/<1-GPU run> output/<split run> step i k field [field ...]
#
# e.g. the surface stress at the seam face and the stress at the centre across it:
#     ... 0 35 1 net_fluxes.ocean.u atmosphere_ocean_interface.fluxes.x_momentum ice.ℵ

using JLD2, Printf

serial_dir, split_dir = ARGS[1], ARGS[2]
step, ig, k = parse.(Int, ARGS[3:5])
names = ARGS[6:end]

serial = load(joinpath(serial_dir, "halos_step$step.jld2"))
rank_files = sort(filter(f -> startswith(f, "halos_step$(step)_rank"), readdir(split_dir)),
                  by = f -> parse(Int, match(r"_rank(\d+)", f)[1]))
ranks = [load(joinpath(split_dir, f)) for f in rank_files]

value(stored, i, j, k) = (a = stored[1]; I = (i, j, k) .- stored[2] .+ 1; all(1 .≤ I .≤ size(a)) ? a[I...] : nothing)

for name in names
    s = serial["fields"][name]
    println("== $name, global column $ig, level $k (step $step)")
    holders = [(r - 1, ig - ranked["i_offset"], 1 ≤ ig - ranked["i_offset"] ≤ ranked["Nx_local"] ? "own" : "halo", ranked["fields"][name])
               for (r, ranked) in enumerate(ranks) if !isnothing(value(ranked["fields"][name], ig - ranked["i_offset"], 1, k))]
    println("   held by: ", join(["rank $r local i = $il ($w)" for (r, il, w, _) in holders], ", "))
    jrange = (s[2][2]):(s[2][2] + size(s[1], 2) - 1)
    ndiff = 0
    for j in jrange
        a = value(s, ig, j, k)
        isnothing(a) && continue
        bs = [value(stored, il, j, k) for (_, il, _, stored) in holders]
        any(b -> !isnothing(b) && b != a, bs) || continue
        ndiff += 1
        println(@sprintf("   j = %3d  1 GPU % .6e  ", j, a), join([isnothing(b) ? "-" : @sprintf("rank %d (%s) % .6e", r, w, b)
                                                            for ((r, _, w, _), b) in zip(holders, bs)], "  "))
    end
    ndiff == 0 && println("   all rows agree")
end
