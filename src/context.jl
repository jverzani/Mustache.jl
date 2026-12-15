## context

## A context stores objects where named values are looked up.
mutable struct Context
    view ## of what? a Dict, Module, CompositeKind, DataFrame.parent.
    parent ## a context or nothing
    _cache::Dict
end


function Context(view, parent=nothing)
    d = Dict()
    d["."] = isa(view, AnIndex) ? view.value : view
    Context(view, parent, d)
end

## used by renderTokens
function ctx_push(ctx::Context, view)
    Context(view, ctx) ## add context as a parent
end

function ctx_pop(ctx::Context)
    ctx.parent
end

function root_context(views...)
    isempty(views) && throw(ArgumentError("At least one view is required"))
    ctx = Context(last(views))
    for view in Iterators.reverse(Base.front(views))
        ctx = Context(view, ctx)
    end
    ctx
end
root_context(views::Tuple, overrides) = Context(overrides, root_context(views...))

# we have some rules here
# * Each part of a dotted name should resolve only against its parent.
# * Any falsey value prior to the last part of the name should yield ''.
# * The first part of a dotted name should resolve as any other name.
function lookup_dotted(ctx::Context, dotted)
    for key in split(dotted, ".")
        nctx = lookup(Context(ctx.view), key)
        falsy(nctx) && return nothing
        ctx = Context(nctx, ctx)
    end
    ctx.view
end

function row_values(view)
    Tables.istable(view) && return nothing
    view isa NamedTuple && return nothing
    isa(view, AbstractString) && return nothing
    vals = try
        collect(view)
    catch
        nothing
    end
    vals isa AbstractVector || return nothing
    length(vals) > 1 || return nothing
    vals
end

function section_values(view)
    vals = row_values(view)
    vals === nothing && return view
    names = try
        propertynames(view)
    catch
        ()
    end
    isempty(names) && return vals
    all(name -> begin
        value = try
            getproperty(view, name)
        catch
            nothing
        end
        !(value isa AbstractArray || value isa Tuple)
    end, names) ? vals : view
end

# look up key in context
function lookup(ctx::Context, key)
    if haskey(ctx._cache, key)
        return ctx._cache[key]
    end

    stripped_key = stripWhitespace(key)
    if all(==('.'), stripped_key) && length(stripped_key) > 1
        context = ctx
        steps = length(stripped_key) - 2
        while steps > 0 && context !== nothing
            context = context.parent
            steps -= 1
        end
        value = context === nothing ? nothing : context.view
        ctx._cache[key] = value
        return value
    end

    # use global lookup down
    global_lookup = false
    if startswith(key, "~")
        global_lookup = true
        key = replace(key, r"^~" => "")
    end

    # begin
    context = ctx
    value = nothing
    while context !== nothing
        value′ = nothing

        ## does name have a .? We first check if it is a key, then use lookup_dotted
        value′ = lookup_in_view(context.view, stripWhitespace(key))
        if value′ === nothing && occursin(r"\.", key)

            value′ = lookup_dotted(context, key)

            if value′ == nothing
                ## do something with "."
                ## we use .[ind] to refer to value in parent of given index;
                m = match(r"^\.\[(.*)\]$", key)


                if m !== nothing
                    idx = first(m.captures)
                    idx == nothing && throw(ArgumentError("XXX"))
                    vals = context.parent.view

                    # this has limited support for indices: "end", or a number, but no
                    # arithmetic, such as `end-1`.
                    ## This is for an iterable; rather than
                    ## limit the type, we let non-iterables error.
                    if true # isa(vals, AbstractVector)  || isa(vals, Tuple) # supports getindex(v, i)?
                        if idx == "end"
                            value′ = AnIndex(-1, vals[end])
                        else
                            ind = Base.parse(Int, idx)
                            value′ = AnIndex(ind, string(vals[ind]))
                        end
                    end
                elseif !global_lookup
                    # the first part of a dotted name resolves like any other name:
                    # keep searching parent contexts unless this context has it
                    first_part = first(split(key, "."))
                    if lookup_in_view(context.view, stripWhitespace(first_part)) !== nothing
                        break
                    end
                end
            end
        end

        if value′ !== nothing
            value = value′
            !global_lookup && break
        end

        context = context.parent
    end

    ## cache
    ctx._cache[key] = value
    return(value)
end

## Lookup value in an object by key
## This of course varies based on the view.
## After checking several specific types, if view is Tables compatible
## this will return "column" corresponding to the key
function lookup_in_view(view, key)
    val = _lookup_in_view(view, key)
    !falsy(val) && return val

    if Tables.istable(view)
        isempty(Tables.rows(view)) && return nothing
        sch = Tables.schema(Tables.rows(view))
        falsy(sch) && return nothing
        k = normalize(key)
        if k ∈ sch.names
            return [row[k] for row ∈ Tables.rows(view)]
        end
    # elseif  is_dataframe(view)

    #     if occursin(r"^:", key)  key = key[2:end] end
    #     key = Symbol(key)
    #     out = nothing
    #     if haskey(view, key)
    #             out = view[1, key] ## first element only
    #     end
    #     out
    else
        __lookup_in_view(view, key)
    end
end

# look up key in view, return `nothing` if not found
function _lookup_in_view(view::AbstractDict, key)
    normalized = normalize(key)
    haskey(view, normalized) && return get(view, normalized, nothing)
    normalized isa Symbol && return get(view, String(normalized), nothing)
    normalized isa String && return get(view, Symbol(normalized), nothing)
    nothing
end

# support legacy use of `first` and `second` as variable names
# referring to piece, otherwise look up value
function _lookup_in_view(view::Pair, key)
    ## is it a symbol?
    key == "first" && return view.first
    key == "second" && return view.second
    view.first == normalize(key) ? view.second : nothing
end

function _lookup_in_view(view::NamedTuple, key)
    key′ = normalize(key)
    key′ isa Symbol || return nothing
    haskey(view, key′) && return getindex(view, key′)
    return nothing
end

function _lookup_in_view(view::Module, key)

    hasmatch = false
    re = Regex("^$key\$")
    for i in names(view, all=true)
        if occursin(re, string(i))
            hasmatch = true
            break
        end
    end

    out = nothing
    if hasmatch
        out = getfield(view, Symbol(key))  ## view.key
    end
    out

end

_lookup_in_view(view, key) = nothing

## Default lookup is likely not great,
function __lookup_in_view(view, key)
    k = normalize(key)
    k′ = Symbol(k)

    # check propertyname, then fieldnames
    if k in propertynames(view)
        getproperty(view, k)
    elseif k′ in propertynames(view)
        getproperty(view, k′)
    else

        nms = fieldnames(typeof(view))

        # we match on symbol or string for fieldname
        if isa(k, Symbol)
            has_match = k in nms
        else
            has_match = Symbol(k) in nms
        end

        out = nothing
        if has_match
            out = getfield(view, Symbol(k))  ## view.key
        end

        out
    end
end
