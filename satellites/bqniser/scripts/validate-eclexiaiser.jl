#!/usr/bin/env julia
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
#
# validate-eclexiaiser.jl — structural check of an eclexiaiser.toml manifest.
#
# Parses the file with Julia's standard-library TOML parser (a full TOML 1.0
# parser, so invalid TOML is rejected) and then requires:
#   * a non-empty `project.name`;
#   * at least one `[[functions]]` entry;
#   * every function to have a non-empty `name` and a non-empty `source`.
#
# Replaces the former inline `python3 -c` step in the dogfood gate (Python is
# banned estate-wide). Tooling only: this is not an FFI or an ABI layer (FFIs
# stay pure Zig, ABIs stay pure Idris2). Uses the standard library only.
#
# Usage: julia scripts/validate-eclexiaiser.jl [path]   (default: eclexiaiser.toml)
# Exit:  0 valid, 1 invalid or unreadable, 2 usage error.

using TOML

nonempty(x) = x isa AbstractString && !isempty(strip(x))

function validate(data)
    errors = String[]
    project = get(data, "project", nothing)
    project isa AbstractDict || (project = Dict{String,Any}())
    nonempty(get(project, "name", "")) || push!(errors, "project.name is required")

    functions = get(data, "functions", nothing)
    if !(functions isa AbstractVector) || isempty(functions)
        push!(errors, "at least one [[functions]] entry is required")
        return errors, project, 0
    end
    for (i, fn) in enumerate(functions)
        if !(fn isa AbstractDict)
            push!(errors, "functions entry $i is not a table")
            continue
        end
        nonempty(get(fn, "name", "")) || push!(errors, "function name cannot be empty (entry $i)")
        if !nonempty(get(fn, "source", ""))
            label = nonempty(get(fn, "name", "")) ? fn["name"] : "entry $i"
            push!(errors, "function $label has no source path")
        end
    end
    return errors, project, length(functions)
end

function main(args)
    length(args) <= 1 || (println(stderr, "usage: validate-eclexiaiser.jl [path]"); return 2)
    path = isempty(args) ? "eclexiaiser.toml" : args[1]
    data = try
        TOML.parsefile(path)
    catch e
        println(stderr, "ERROR: cannot read or parse $path: ",
                sprint(showerror, e))
        return 1
    end
    errors, project, n = validate(data)
    if !isempty(errors)
        for e in errors
            println(stderr, "ERROR: ", e)
        end
        return 1
    end
    println("Valid: ", project["name"], " (", n, " function(s))")
    return 0
end

abspath(PROGRAM_FILE) == abspath(@__FILE__) && exit(main(ARGS))
