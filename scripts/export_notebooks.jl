#!/usr/bin/env julia
# Pure-Julia content-addressed notebook export runner for GroupTherapyOrg/actions.
#
# Supports both:
#   - A custom jobs script defining `notebook_jobs() -> Vector{Tuple{String,String}}`
#     (e.g. Snapshot.jl's docs/notebook_jobs.jl), OR
#   - A direct directory / file / comma-separated list of `.jl` Pluto notebooks
#     (zero boilerplate for end users).
#
# Uses Snapshot.jl's built-in content-addressed export cache (`cache_dir`),
# writes `index.json`, prints a Markdown table to `$GITHUB_STEP_SUMMARY`, and
# optionally runs a pure-Julia coverage gate script.

using Snapshot
import JSON

const OUT_DIR = get(ENV, "GT_OUTPUT_DIR", "docs/notebooks-static")
const CACHE_DIR = get(ENV, "GT_CACHE_DIR", ".snapshot-cache")
const USE_CACHE = get(ENV, "GT_USE_CACHE", "true") == "true"
const JOBS_SCRIPT = strip(get(ENV, "GT_JOBS_SCRIPT", ""))
const NOTEBOOKS_ARG = strip(get(ENV, "GT_NOTEBOOKS", ""))
const PATTERN = strip(get(ENV, "GT_PATTERN", ""))
const FRAGMENT = get(ENV, "GT_FRAGMENT", "true") == "true"
const FRAG_DEPS = Symbol(get(ENV, "GT_FRAGMENT_DEPS", "host"))
const ASSETS_BASE = get(ENV, "GT_ASSETS_BASE", "__PI_ASSETS_BASE__")
const SINGLE_FILE = get(ENV, "GT_SINGLE_FILE", "false") == "true"
const VERIFY = get(ENV, "GT_VERIFY", "true") == "true"
const ORACLE_SAMPLES = parse(Int, get(ENV, "GT_ORACLE_SAMPLES", "5"))
const OPT_RAW = strip(get(ENV, "GT_OPTIMIZE", "size"))
const COVERAGE_GATE = strip(get(ENV, "GT_COVERAGE_GATE", ""))

const OPTIMIZE = if OPT_RAW in ("false", "0", "off", "none", "")
    false
elseif OPT_RAW == "true"
    true
else
    Symbol(OPT_RAW)
end

function _frontmatter_field(src::String, key::String)
    m = match(Regex("^#>\\s+$(key)\\s*=\\s*\"(.*)\"\\s*\$", "m"), src)
    m === nothing ? nothing : String(m.captures[1])
end

const PLUTO_MAGIC = "### A Pluto.jl notebook ###"

function _is_pluto_notebook(path::AbstractString)::Bool
    endswith(path, ".jl") || return false
    isfile(path) || return false
    try
        open(path, "r") do io
            eof(io) && return false
            line = lstrip(readline(io), '\ufeff')
            return startswith(strip(line), PLUTO_MAGIC)
        end
    catch
        return false
    end
end

function _discover_jobs()::Vector{Tuple{String,String}}
    if !isempty(JOBS_SCRIPT) && isfile(JOBS_SCRIPT)
        mod = Module(:GTJobs)
        Base.include(mod, abspath(JOBS_SCRIPT))
        return Base.invokelatest(getfield(mod, :notebook_jobs))
    end
    isempty(NOTEBOOKS_ARG) && error(
        "No notebooks specified: set either `jobs-script` or `notebooks` input.")
    jobs = Tuple{String,String}[]
    seen_slugs = Set{String}()
    function _unique_slug(base::String)::String
        slug = base
        n = 2
        while slug in seen_slugs
            slug = "$(base)_$(n)"
            n += 1
        end
        push!(seen_slugs, slug)
        return slug
    end
    for raw in split(NOTEBOOKS_ARG, ',')
        p = strip(raw)
        isempty(p) && continue
        if isdir(p)
            p_norm = rstrip(p, ['/', '\\'])
            isempty(p_norm) && (p_norm = p)
            found = String[]
            for (root, dirs, files) in walkdir(p_norm)
                filter!(d -> !startswith(d, ".") && d != "node_modules", dirs)
                sort!(dirs)
                for fn in sort(files)
                    endswith(fn, ".jl") || continue
                    startswith(fn, ".") && continue
                    occursin("backup", fn) && continue
                    full = joinpath(root, fn)
                    _is_pluto_notebook(full) || continue
                    push!(found, full)
                end
            end
            for full in sort!(found)
                rel = relpath(full, p_norm)
                base_slug = replace(splitext(rel)[1], r"[/\\ ]+" => "_")
                push!(jobs, (full, _unique_slug(base_slug)))
            end
        elseif isfile(p)
            _is_pluto_notebook(p) || continue
            base_slug = replace(splitext(basename(p))[1], " " => "_")
            push!(jobs, (p, _unique_slug(base_slug)))
        else
            error("Notebook path not found: $(p)")
        end
    end
    return jobs
end

function _read_counts(out_dir::AbstractString, slug::AbstractString)
    dir = joinpath(out_dir, slug * ".islands")
    islands = degraded = 0
    wasm_bytes = 0
    if isdir(dir)
        for fn in readdir(dir)
            endswith(fn, ".wasm") && (wasm_bytes += filesize(joinpath(dir, fn)))
        end
    end
    rp = joinpath(dir, "report.json")
    if isfile(rp)
        r = JSON.parsefile(rp)
        islands = count(g -> g["judgement"] != "fallback", r)
        degraded = count(g -> g["judgement"] == "fallback", r)
    end
    ci = cf = ct = 0
    cp = joinpath(dir, "coverage.json")
    if isfile(cp)
        cells = get(JSON.parsefile(cp), "cells", Dict())
        ci = get(cells, "interactive", 0)
        cf = get(cells, "fallback", 0)
        ct = get(cells, "total", 0)
    end
    (; islands, degraded, cells_interactive=ci, cells_fallback=cf, cells_total=ct,
       wasm_kb=round(wasm_bytes / 1024; digits=1))
end

function main()
    mkpath(OUT_DIR)
    USE_CACHE && mkpath(CACHE_DIR)
    
    all_jobs = _discover_jobs()
    isempty(all_jobs) && error("No Pluto notebooks found for jobs-script=$(repr(JOBS_SCRIPT)) notebooks=$(repr(NOTEBOOKS_ARG))")
    jobs = isempty(PATTERN) ? all_jobs : filter(j -> occursin(PATTERN, j[2] * ".jl") || j[2] == PATTERN, all_jobs)
    isempty(jobs) && error("No notebooks matched pattern=$(repr(PATTERN))")
    
    index_path = joinpath(OUT_DIR, "index.json")
    old_index = isfile(index_path) ? Dict(String(e["slug"]) => e for e in JSON.parsefile(index_path)) : Dict{String,Any}()
    entries = Any[old_index[j[2]] for j in all_jobs if haskey(old_index, j[2]) && !any(x -> x[2] == j[2], jobs)]
    
    rows = NamedTuple[]
    t_all = time()
    hits = 0
    misses = 0
    
    for (i, (src_path, slug)) in enumerate(jobs)
        src = read(src_path, String)
        html_name = slug * ".html"
        staged_path = src_path
        if basename(src_path) != slug * ".jl"
            staged_path = joinpath(mktempdir(), slug * ".jl")
            cp(src_path, staged_path)
        end
    
        t0 = time()
        cache_hit = false
        if USE_CACHE
            key = Snapshot.notebook_export_cache_key(
                staged_path;
                therapy=true, theme_picker=false, single_file=SINGLE_FILE,
                fragment=FRAGMENT, fragment_dependencies=FRAG_DEPS,
                assets_base=ASSETS_BASE, optimize=OPTIMIZE,
                verify=VERIFY, oracle_samples=ORACLE_SAMPLES,
            )
            if Snapshot.restore_cached_export(CACHE_DIR, key, OUT_DIR, slug) !== nothing
                cache_hit = true
                hits += 1
            end
        end
    
        entry = Dict{String,Any}(
            "slug" => slug,
            "html" => html_name,
            "title" => something(_frontmatter_field(src, "title"), replace(slug, "_" => " ")),
            "description" => something(_frontmatter_field(src, "description"), ""),
            "image" => something(_frontmatter_field(src, "image"), "island-demo.svg"),
        )
    
        if !cache_hit
            misses += 1
            println("[$(i)/$(length(jobs))] exporting $(slug)...")
            try
                export_notebook(
                    staged_path;
                    output_dir=OUT_DIR,
                    therapy=true,
                    theme_picker=false,
                    fragment=FRAGMENT,
                    fragment_dependencies=FRAG_DEPS,
                    assets_base=ASSETS_BASE,
                    single_file=SINGLE_FILE,
                    optimize=OPTIMIZE,
                    verify=VERIFY,
                    oracle_samples=ORACLE_SAMPLES,
                    cache_dir=USE_CACHE ? CACHE_DIR : nothing,
                    use_cache=USE_CACHE,
                )
                isfile(joinpath(OUT_DIR, html_name)) || error("export produced no HTML for $(slug)")
            catch e
                entry["status"] = "failed"
                entry["error"] = first(sprint(showerror, e), 500)
                @error "export failed" slug exception = (e, catch_backtrace())
            end
        else
            println("[$(i)/$(length(jobs))] cache hit: $(slug)")
        end
    
        elapsed = round(time() - t0; digits=1)
        entry["seconds"] = elapsed
        if get(entry, "status", "") != "failed"
            c = _read_counts(OUT_DIR, slug)
            entry["islands"] = c.islands
            entry["degraded"] = c.degraded
            entry["cells_interactive"] = c.cells_interactive
            entry["cells_fallback"] = c.cells_fallback
            entry["cells_total"] = c.cells_total
            entry["wasm_kb"] = c.wasm_kb
            entry["status"] = if c.cells_fallback > 0 && c.cells_interactive > 0
                "limited"
            elseif c.islands > 0 || c.cells_interactive > 0
                "interactive"
            else
                "static"
            end
            push!(rows, (; slug, status=entry["status"], ci=c.cells_interactive,
                ct=c.cells_total, cf=c.cells_fallback, wasm_kb=c.wasm_kb,
                cache=cache_hit ? "hit" : "miss", elapsed))
        else
            push!(rows, (; slug, status="failed", ci=0, ct=0, cf=0, wasm_kb=0.0,
                cache="miss", elapsed))
        end
        push!(entries, entry)
        write(index_path, JSON.json(entries, 2))
    end
    
    # Preserve canonical ordering from all_jobs
    order = Dict(slug => idx for (idx, (_, slug)) in enumerate(all_jobs))
    sort!(entries; by=e -> get(order, String(e["slug"]), typemax(Int)))
    write(index_path, JSON.json(entries, 2))
    
    total_elapsed = round(time() - t_all; digits=1)
    failed = [e["slug"] for e in entries if get(e, "status", "") == "failed"]
    
    summary_path = get(ENV, "GITHUB_STEP_SUMMARY", "")
    if !isempty(summary_path)
        open(summary_path, "a") do io
            println(io, "### Snapshot Notebook Exports (`$(OUT_DIR)`)")
            println(io, "Completed $(length(jobs)) notebook(s) in `$(total_elapsed)s` (`$(hits)` cache hits, `$(misses)` compiled).")
            println(io)
            println(io, "| Notebook | Status | Interactive Cells | WASM | Cache | Time |")
            println(io, "| --- | --- | ---: | ---: | --- | ---: |")
            for r in rows
                println(io, "| `$(r.slug)` | $(r.status) | $(r.ci)/$(r.ct) | $(r.wasm_kb) KB | $(r.cache) | $(r.elapsed)s |")
            end
            println(io)
        end
    end
    
    isempty(failed) || error("Notebook export failed for: $(join(failed, ", "))")
    
    if !isempty(COVERAGE_GATE) && isempty(PATTERN)
        println("[grouptherapy/export-notebooks] running coverage gate: $(COVERAGE_GATE)")
        run(`$(Base.julia_cmd()) --startup-file=no $(COVERAGE_GATE) $(index_path)`)
    end
end

main()
