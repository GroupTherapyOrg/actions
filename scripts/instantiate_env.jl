#!/usr/bin/env julia
# Self-healing, fast Julia environment bootstrap for GroupTherapyOrg CI.
#
# Uses the fast Julia PkgServer by default. If resolution fails (for example,
# right after a brand-new General registry release before PkgServer syncs),
# automatically falls back to updating General over git once and retries.
# Never destroys and re-clones the General registry on every job.

import Pkg

const PROJECT = length(ARGS) >= 1 ? ARGS[1] : "."
const DO_PRECOMPILE = get(ENV, "GT_PRECOMPILE", "true") == "true"
const FRESH_REGISTRY = get(ENV, "GT_FRESH_REGISTRY", "false") == "true"
const REQUIRE_SPECS = strip(get(ENV, "GT_REQUIRE_PACKAGES", ""))

function _instantiate_once(; resolve::Bool=true)
    Pkg.activate(PROJECT; io=stdout)
    if resolve
        Pkg.resolve(; io=stdout)
    end
    Pkg.instantiate(; io=stdout)
end

function main()
    t0 = time()
    if FRESH_REGISTRY
        println("[grouptherapy/setup] fresh-registry=true: updating registries")
        Pkg.Registry.update(; io=stdout)
    end
    
    try
        _instantiate_once(; resolve=!isfile(joinpath(PROJECT, "Manifest.toml")) || FRESH_REGISTRY)
    catch e
        @warn "[grouptherapy/setup] initial instantiate failed; retrying with fresh General registry" exception = e
        withenv("JULIA_PKG_SERVER" => "") do
            if !any(r -> r.name == "General", Pkg.Registry.reachable_registries())
                Pkg.Registry.add("General"; io=stdout)
            else
                Pkg.Registry.update("General"; io=stdout)
            end
            _instantiate_once(; resolve=true)
        end
    end
    
    if DO_PRECOMPILE
        Pkg.precompile(; io=stdout)
    end
    
    # Optional version-floor sanity checks: e.g. "WasmTarget>=0.7.0,Therapy>=0.4.0"
    deps = Pkg.dependencies()
    by_name = Dict(info.name => info for info in values(deps))
    if !isempty(REQUIRE_SPECS)
        for spec in split(REQUIRE_SPECS, ',')
            s = strip(spec)
            isempty(s) && continue
            m = match(r"^([A-Za-z0-9_]+)\s*>=\s*([0-9]+\.[0-9]+(?:\.[0-9]+)?)$", s)
            m === nothing && error("invalid require-packages spec: $(repr(s))")
            name, minv = String(m.captures[1]), VersionNumber(m.captures[2])
            haskey(by_name, name) || error("required package $(name) not resolved in $(PROJECT)")
            v = by_name[name].version
            (v !== nothing && v >= minv) ||
                error("package $(name) resolved $(v), expected >= $(minv)")
        end
    end
    
    elapsed = round(time() - t0; digits=1)
    highlight = ["WasmTarget", "Therapy", "Snapshot", "WasmMakie", "Pluto"]
    versions = String[]
    for name in highlight
        haskey(by_name, name) || continue
        info = by_name[name]
        v = info.version === nothing ? "dev" : "v$(info.version)"
        push!(versions, "$(name) $(v)")
    end
    println("[grouptherapy/setup] ready in $(elapsed)s: " * (isempty(versions) ? PROJECT : join(versions, ", ")))
    
    summary_path = get(ENV, "GITHUB_STEP_SUMMARY", "")
    if !isempty(summary_path)
        open(summary_path, "a") do io
            println(io, "### GroupTherapy Setup (`$(PROJECT)`)")
            println(io, "- Julia: `$(VERSION)` | Elapsed: `$(elapsed)s` | Depot cache hit: `$(get(ENV, "GT_DEPOT_CACHE_HIT", "false"))`")
            if !isempty(versions)
                println(io, "- Stack: " * join(("`$(v)`" for v in versions), " · "))
            end
            println(io)
        end
    end
end

main()
