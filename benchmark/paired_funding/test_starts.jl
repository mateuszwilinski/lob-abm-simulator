# From the repository root, with the same environment as the study:
# julia --startup-file=no --project=. benchmark/paired_funding/test_starts.jl OUT/design
using Test
if abspath(PROGRAM_FILE) == @__FILE__
    include("main.jl")
    using .PairedFunding: D, opening, reusable, ownership_changes, write_manifest
end

function test_starts(d)
    content = D.content_digest()
    function pair(seed, volume, regime)
        c = opening(d, seed, volume, regime, "common"; content)
        n = opening(d, seed, volume, regime, "natural"; content)
        return c, n
    end
    @testset "Natural and common starts" begin
        c, n = pair(17, 100, "generous")
        @test reusable(c, n)
        @test c.state.messages !== n.state.messages
        @test c.state.agents !== n.state.agents
        @test c.state.book.ledger.accounts[1] !== n.state.book.ledger.accounts[1]
        @test all(o -> c.state.agents[o.owner].orders[o.id].size !==
                       n.state.agents[o.owner].orders[o.id].size, c.frozen)
        @test_throws AssertionError reusable(c, merge(n, (; cfg_text="altered")))
        @test_throws AssertionError reusable(c, merge(n, (; fields=merge(n.fields, (; tie_hash="x")))))
        @test_throws AssertionError reusable(c, merge(n, (; extra=merge(n.extra, (; first_id=99)))))
        n.plan.owners[1] = 0
        @test_throws AssertionError reusable(c, n)

        changed, original = pair(24, 100, "generous")
        @test !reusable(changed, original)
        @test ownership_changes(original, changed.plan.owners) == (0, 1, 0, 2, 2)
        @test (original.frozen[53].owner, changed.frozen[53].owner) == (603, 37)
        @test reusable(pair(24, 100, "extreme")...)

        deep, natural = pair(17, 1000, "five")
        @test !reusable(deep, natural)
        @test count(deep.plan.owners .!= natural.plan.owners) == 34
        @test (natural.frozen[786].sampled, natural.frozen[786].owner) == (99, 664)
        @test deep.minimums[3] == 6
        @test deep.extra.raw_prefix_100 == c.fields.raw_hash
        @test deep.fields.order_hash == D.PILOT_SPEC["common_sha256"]["17-1000"]
        @test natural.fields.order_hash == D.PILOT_SPEC["natural_sha256"]["17-1000-five"]

        mktempdir() do dir
            write_manifest(dir, d, 17, 0)
            rows = split.(readlines(joinpath(dir, "starts.csv")), ',')
            @test length(rows) == 15
            @test all(r -> length(r) == length(first(rows)), rows)
            @test length(unique(r[6] for r in rows[2:end])) == 7
            @test all(r -> (r[7] == "1") == (r[4] == "natural"), rows[2:end])
            @test length(readlines(joinpath(dir, "orders.csv"))) == 1
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    test_starts(D.verify_design(only(ARGS)))
end
