# The script can be invoked with --project pointing at an untouched IIc extraction.
include("common.jl")
environment("existing",SPEC["chartist_sha256"])
s=X.setup(configuration("F",17,"unrestricted"))
r=X.simulate(s)
fp=fingerprint(s,r)
anchor(fp)
row(only(ARGS),fp)
println(fp)
