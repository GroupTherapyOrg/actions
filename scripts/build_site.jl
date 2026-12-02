#!/usr/bin/env julia
# Pure-Julia Therapy.jl static site build wrapper with bundle summary & sanity checks.

const PROJECT = get(ENV, "GT_PROJECT", "docs")
const APP_SCRIPT = get(ENV, "GT_APP", "docs/app.jl")
const OUTPUT_DIR = get(ENV, "GT_OUTPUT_DIR", "docs/dist")
const OPT_LEVEL = get(ENV, "GT_OPTIMIZE", "3")

function main()
    t0 = time()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(PROJECT) --optimize=$(OPT_LEVEL) $(APP_SCRIPT) build`
    println("[grouptherapy/build-site] running: $(cmd)")
    run(cmd)
    elapsed = round(time() - t0; digits=1)
    
    isdir(OUTPUT_DIR) || error("Therapy build did not produce output directory: $(OUTPUT_DIR)")
    isfile(joinpath(OUTPUT_DIR, "index.html")) || error("Therapy build missing index.html in $(OUTPUT_DIR)")
    nojekyll = joinpath(OUTPUT_DIR, ".nojekyll")
    isfile(nojekyll) || write(nojekyll, "")
    
    # Collect bundle metrics for $GITHUB_STEP_SUMMARY
    total_bytes = 0
    html_count = 0
    wasm_files = Tuple{String,Int}[]
    for (root, _, files) in walkdir(OUTPUT_DIR)
        for f in files
            p = joinpath(root, f)
            sz = filesize(p)
            total_bytes += sz
            endswith(f, ".html") && (html_count += 1)
            endswith(f, ".wasm") && push!(wasm_files, (relpath(p, OUTPUT_DIR), sz))
        end
    end
    sort!(wasm_files; by=x -> -x[2])
    
    total_kb = round(total_bytes / 1024; digits=1)
    wasm_total_kb = round(sum(x[2] for x in wasm_files; init=0) / 1024; digits=1)
    println("[grouptherapy/build-site] built $(html_count) HTML pages + $(length(wasm_files)) WASM modules ($(wasm_total_kb) KB wasm, $(total_kb) KB total) in $(elapsed)s")
    
    summary_path = get(ENV, "GITHUB_STEP_SUMMARY", "")
    if !isempty(summary_path)
        open(summary_path, "a") do io
            println(io, "### Therapy Site Build (`$(OUTPUT_DIR)`)")
            println(io, "- Built `$(html_count)` pages + `$(length(wasm_files))` WASM modules (`$(wasm_total_kb) KB` WASM, `$(total_kb) KB` total) in `$(elapsed)s`.")
            if !isempty(wasm_files)
                println(io)
                println(io, "<details><summary>Top WebAssembly bundles</summary>\n")
                println(io, "| Module | Size |")
                println(io, "| --- | ---: |")
                for (rel, sz) in first(wasm_files, 15)
                    println(io, "| `$(rel)` | $(round(sz / 1024; digits=1)) KB |")
                end
                println(io, "\n</details>")
            end
            println(io)
        end
    end
end

main()
