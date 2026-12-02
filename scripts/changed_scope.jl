#!/usr/bin/env julia
# Conservative, never-brittle git-diff scope classifier (pure Julia stdlibs).
#
# Golden rule: false positives are safe; false negatives are forbidden.
# Any unknown path, workflow edit, Project.toml change, shallow clone without
# base SHA, push to default branch, or `[ci full]` marker sets run-all=true.

function _write_output(io::IO, k::AbstractString, v::AbstractString)
    println(io, "$(k)=$(v)")
end

function _glob_match(pattern::AbstractString, path::AbstractString)::Bool
    p = strip(pattern)
    isempty(p) && return false
    buf = IOBuffer()
    print(buf, "^")
    i = firstindex(p)
    while i <= lastindex(p)
        c = p[i]
        if c == '*'
            nxt = nextind(p, i)
            if nxt <= lastindex(p) && p[nxt] == '*'
                nxt2 = nextind(p, nxt)
                if nxt2 <= lastindex(p) && p[nxt2] == '/'
                    print(buf, "(?:.*/)?")
                    i = nextind(p, nxt2)
                    continue
                else
                    print(buf, ".*")
                    i = nextind(p, nxt)
                    continue
                end
            else
                print(buf, "[^/]*")
            end
        elseif c in ('.', '+', '?', '^', '$', '(', ')', '[', ']', '{', '}', '|', '\\')
            print(buf, '\\', c)
        else
            print(buf, c)
        end
        i = nextind(p, i)
    end
    print(buf, "\$")
    return occursin(Regex(String(take!(buf))), path)
end

_matches_any(globs::Vector{String}, path::AbstractString) = any(g -> _glob_match(g, path), globs)
_split_globs(s::AbstractString) = String[strip(x) for x in split(s, ',') if !isempty(strip(x))]

function _json_str_array(items::Vector{String})::String
    esc(s) = "\"" * replace(replace(s, "\\" => "\\\\"), "\"" => "\\\"") * "\""
    return "[" * join(esc.(items), ",") * "]"
end

function main()
    event_name = get(ENV, "GITHUB_EVENT_NAME", "")
    force_all = get(ENV, "GT_FORCE", "false") == "true"
    commit_msg = get(ENV, "GT_COMMIT_MESSAGE", "")
    base_ref = strip(get(ENV, "GT_BASE_REF", ""))

    src_globs = _split_globs(get(ENV, "GT_SRC_GLOBS", "src/**,assets/**,Project.toml,Manifest.toml"))
    docs_globs = _split_globs(get(ENV, "GT_DOCS_GLOBS", "docs/**,README.md"))
    test_globs = _split_globs(get(ENV, "GT_TEST_GLOBS", "test/**"))
    nb_globs = _split_globs(get(ENV, "GT_NOTEBOOK_GLOBS", "test/notebooks/**/*.jl,notebooks/**/*.jl"))
    always_full_globs = String[
        ".github/workflows/**",
        "Project.toml",
        "Manifest.toml",
        "docs/Project.toml",
        "docs/Manifest.toml",
    ]

    run_all = force_all ||
              event_name in ("workflow_dispatch", "schedule") ||
              occursin("[ci full]", lowercase(commit_msg))

    changed_files = String[]
    reason = ""

    if run_all
        reason = "forced or non-diff event ($(event_name))"
    elseif isempty(base_ref) || base_ref == "0000000000000000000000000000000000000000"
        run_all = true
        reason = "no valid base commit available"
    else
        try
            out = read(`git diff --name-only $(base_ref)...HEAD`, String)
            changed_files = String[strip(x) for x in split(out, '\n') if !isempty(strip(x))]
            if isempty(changed_files)
                run_all = true
                reason = "empty diff (conservative fallback)"
            end
        catch
            try
                out = read(`git diff --name-only $(base_ref) HEAD`, String)
                changed_files = String[strip(x) for x in split(out, '\n') if !isempty(strip(x))]
                if isempty(changed_files)
                    run_all = true
                    reason = "empty diff"
                end
            catch
                run_all = true
                reason = "git diff unavailable (shallow checkout fallback)"
            end
        end
    end

    src_changed = false
    docs_changed = false
    tests_changed = false
    notebooks_changed = false
    changed_notebooks = String[]

    if !run_all
        for f in changed_files
            if _matches_any(always_full_globs, f)
                run_all = true
                reason = "core config/workflow changed: $(f)"
                break
            end
            matched = false
            if _matches_any(src_globs, f)
                src_changed = true
                matched = true
            end
            if _matches_any(nb_globs, f)
                notebooks_changed = true
                push!(changed_notebooks, f)
                matched = true
            end
            if _matches_any(docs_globs, f)
                docs_changed = true
                matched = true
            end
            if _matches_any(test_globs, f)
                tests_changed = true
                matched = true
            end
            if !matched && !endswith(f, ".md") && !startswith(f, ".gitignore")
                run_all = true
                reason = "unclassified file changed: $(f)"
                break
            end
        end
    end

    if run_all
        src_changed = true
        docs_changed = true
        tests_changed = true
        notebooks_changed = true
    end

    run_tests = run_all || src_changed || tests_changed || notebooks_changed
    run_e2e = run_all || src_changed || tests_changed || docs_changed
    run_docs = run_all || src_changed || docs_changed || notebooks_changed
    run_notebooks = run_all || src_changed || notebooks_changed

    gh_out = get(ENV, "GITHUB_OUTPUT", "")
    io = isempty(gh_out) ? stdout : open(gh_out, "a")
    try
        _write_output(io, "run-all", string(run_all))
        _write_output(io, "src-changed", string(src_changed))
        _write_output(io, "docs-changed", string(docs_changed))
        _write_output(io, "tests-changed", string(tests_changed))
        _write_output(io, "notebooks-changed", string(notebooks_changed))
        _write_output(io, "run-tests", string(run_tests))
        _write_output(io, "run-e2e", string(run_e2e))
        _write_output(io, "run-docs", string(run_docs))
        _write_output(io, "run-notebooks", string(run_notebooks))
        _write_output(io, "changed-notebooks-json", _json_str_array(changed_notebooks))
    finally
        io === stdout || close(io)
    end

    println("[grouptherapy/changed-scope] run-all=$(run_all) tests=$(run_tests) e2e=$(run_e2e) docs=$(run_docs) notebooks=$(run_notebooks)" *
            (isempty(reason) ? " ($(length(changed_files)) files)" : " ($(reason))"))
end

main()
