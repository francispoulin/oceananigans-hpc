# For saved fields ([test] halo_steps), the largest difference between 1 GPU and a split run in every owned global
# column, to see whether differences sit at the seam, fill one rank, or are everywhere. Owned columns, interior rows
# and levels only (1 ≤ j ≤ Ny, 1 ≤ k ≤ Nz; set HALOS=1 to include the saved halo rows and levels). Columns that agree
# exactly are not printed.
#
#     julia --project=. column_differences.jl output/<1-GPU run> output/<split run> step field [field ...]

using JLD2, Printf

serial_dir, split_dir = ARGS[1], ARGS[2]
step = parse(Int, ARGS[3])
names = ARGS[4:end]

serial = load(joinpath(serial_dir, "halos_step$step.jld2"))
rank_files = sort(filter(f -> startswith(f, "halos_step$(step)_rank"), readdir(split_dir)),
                  by = f -> parse(Int, match(r"_rank(\d+)", f)[1]))
ranks = [load(joinpath(split_dir, f)) for f in rank_files]
halos = get(ENV, "HALOS", "0") == "1"
Ny, Nz = serial["Ny"], serial["Nz"]

for name in names
    s, s0 = serial["fields"][name]
    scale = maximum(x -> isfinite(x) ? abs(x) : zero(x), s)
    println("== $name (step $step): per owned column, values that differ and largest |difference| / max |1 GPU| (= $(@sprintf("%.2e", scale)))")
    nprinted = 0
    for (r, ranked) in enumerate(ranks)
        a, a0 = ranked["fields"][name]
        for il in 1:ranked["Nx_local"]
            ig = il + ranked["i_offset"]
            ia = il - a0[1] + 1
            1 ≤ ia ≤ size(a, 1) || continue
            n, worst, where = 0, 0.0, (0, 0)
            for ja in axes(a, 2), ka in axes(a, 3)
                j, k = ja + a0[2] - 1, ka + a0[3] - 1
                halos || (1 ≤ j ≤ Ny && (size(a, 3) == 1 || 1 ≤ k ≤ Nz)) || continue   # 2D fields: any k
                I = (ig, j, k) .- s0 .+ 1
                all(1 .≤ I .≤ size(s)) || continue
                x, y = s[I...], a[ia, ja, ka]
                isequal(x, y) && continue
                n += 1
                d = abs(x - y) / scale
                (isnan(d) || d > worst) && ((worst, where) = (d, (j, k)))
            end
            n == 0 && continue
            nprinted += 1
            println(@sprintf("   i = %2d (rank %d local %2d): %5d differ, largest %.1e at j = %3d, k = %2d", ig, r - 1, il, n, worst, where...))
        end
    end
    nprinted == 0 && println("   every owned column agrees")
end
