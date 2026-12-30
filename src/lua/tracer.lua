-- tracer.lua -- a module for tracing.
-- It creates spans by function call_span(name, func, ...).
-- It records selected spans (name, id, parent_id, start/end time)
-- by user-defined callback set via on_span_end().
-- The decision on whether or not to keep a trace is made once,
-- at the root span, based on a probability set
-- by the `set_trace_probability(p)` function. Introduced in gh-12998.

local fiber = require('fiber')
local ffi = require('ffi')
local clock = require('clock')
local utils = require('internal.utils')
local log = require('log')
local json = require('json')

local record_span = nil
local current_span_by_fiber = {}

ffi.cdef([[
    void tracer_set_probability(double p);
    double tracer_get_probability(void);
    int64_t real_random_in_range(int64_t min, int64_t max);
]])

local MAX_INT64 = 9223372036854775807LL

-- Means that the trace has not yet begun.
local NO_SPAN_ID = 0ULL

-- Means that the current trace is marked as one that should not be recorded.
local UNRECORDED_SPAN_ID = 1ULL

local function set_trace_probability(p)
    utils.check_param(p, "probability", "number", 2)
    if not (p >= 0 and p <= 1) then
        box.error(box.error.ILLEGAL_PARAMS,
                  'probability must be between 0 and 1', 2)
    end
    ffi.C.tracer_set_probability(p)
end

local function get_trace_probability()
    return ffi.C.tracer_get_probability()
end

local function on_span_end(func)
    if func ~= nil then
        utils.check_param(func, "func", "function", 2)
    end
    record_span = func
end

local function to_hex16(v)
    if v == nil or v == 0 then return "" end
        local u = ffi.cast("uint64_t", v)
        local hi = tonumber(ffi.cast("uint32_t", u / 0x100000000ULL))
        local lo = tonumber(ffi.cast("uint32_t", u % 0x100000000ULL))
    return string.format("%08X%08X", hi, lo)
end

local function trace_id_string(root_span_id, root_fiber_id)
    return to_hex16(root_span_id) .. to_hex16(root_fiber_id)
end

local function create_span(name, parent_span_id)
    local span = {
        id = ffi.C.real_random_in_range(2, MAX_INT64),
        trace_id_root_span_id = 0,
        trace_id_root_fiber_id = 0,
        parent_id = parent_span_id,
        name = name,
        start_time = clock.realtime64(),
        _start_monotonic = clock.monotonic64(),
        end_time = 0,
    }
    return span
end

local function call_span(name, func, ...)
    utils.check_param(name, "name", "string", 2)
    utils.check_param(func, "func", "function", 2)
    local f = fiber.self()
    local parent_span_id = fiber._internal.get_span_id(f)
    local trace_id = trace_id_string(fiber._internal.get_trace_id(f))
    local prev_span = current_span_by_fiber[trace_id]
    local trace_enable
    if parent_span_id == NO_SPAN_ID then
        if record_span ~= nil then
            trace_enable = math.random() < ffi.C.tracer_get_probability()
        else
            trace_enable = false
        end
    elseif parent_span_id == UNRECORDED_SPAN_ID then
        return func(...)
    else
        trace_enable = true
    end

    local id
    local span
    if trace_enable then
        span = create_span(name, parent_span_id)
        id = span.id
        local trace_id_root_span_id
        local trace_id_root_fiber_id
        if parent_span_id == NO_SPAN_ID then
            trace_id_root_span_id = id
            trace_id_root_fiber_id = f:id()
            fiber._internal.set_trace_id(f, trace_id_root_span_id,
                                         trace_id_root_fiber_id)
            trace_id = trace_id_string(trace_id_root_span_id,
                                       trace_id_root_fiber_id)
        else
            trace_id_root_span_id, trace_id_root_fiber_id =
                fiber._internal.get_trace_id(f)
        end
        span.trace_id_root_span_id = trace_id_root_span_id
        span.trace_id_root_fiber_id = trace_id_root_fiber_id
        current_span_by_fiber[trace_id] = span
    else
        id = UNRECORDED_SPAN_ID
    end

    fiber._internal.set_span_id(f, id)
    local results = utils.table_pack(pcall(func, ...))

    fiber._internal.set_span_id(f, parent_span_id)
    current_span_by_fiber[trace_id] = prev_span
    if parent_span_id == NO_SPAN_ID then
        fiber._internal.set_trace_id(f, 0, 0)
    end

    if trace_enable then
        span.end_time = span.start_time + clock.monotonic64() -
                        span._start_monotonic
        span._start_monotonic = nil
        if record_span then
            local ok, err = pcall(record_span, span)
            if not ok then
                log.error('tracer: error while recording span: %s', err)
            end
        end
    end

    if not results[1] then
        local err = results[2]
        if box.error.is(err) then
            box.error(err, 2)
        else
            box.error({reason = tostring(err)}, 2)
        end
    end
    return unpack(results, 2, results.n)
end

local function check_required_fields(tbl, prefix, fields)
    for _, field in ipairs(fields) do
        local name, field_type = field[1], field[2]
        if tbl[name] == nil then
            box.error(box.error.ILLEGAL_PARAMS,
                      prefix .. name .. " is required", 2)
        end
        utils.check_param(tbl[name], prefix .. name, field_type, 2)
    end
end

local function convert_otlp(storage_spans, opts)
    local span_required_fields = {
        {"id", "number"},
        {"name", "string"},
        {"trace_id_root_span_id", "number"},
        {"trace_id_root_fiber_id", "number"},
        {"parent_id", "number"},
        {"start_time", "number"},
        {"end_time", "number"},
    }

    local opts_required_fields = {
        {"service_name", "string"},
        {"scope_name", "string"},
        {"scope_version", "string"},
    }

    utils.check_param(storage_spans, "storage_spans", "table", 2)
    utils.check_param(opts, "opts", "table", 2)
    check_required_fields(opts, "opts.", opts_required_fields)

    local storage_spans_otlp = {}

    local function to_dec64(v)
    local u = ffi.cast("uint64_t", v)
    local hi = tonumber(ffi.cast("uint32_t", u / 0x100000000ULL))
    local lo = tonumber(ffi.cast("uint32_t", u % 0x100000000ULL))
    return tostring(hi) .. string.format("%010d", lo)
end

    for _, span in ipairs(storage_spans) do
        utils.check_param(span, "span", "table", 2)
        check_required_fields(span, "span.", span_required_fields)
        local span_otlp = {
            traceId           = trace_id_string(span.trace_id_root_span_id,
                                                span.trace_id_root_fiber_id),
            spanId            = to_hex16(span.id),
            parentSpanId      = to_hex16(span.parent_id),
            name              = span.name,
            startTimeUnixNano = to_dec64(span.start_time),
            endTimeUnixNano   = to_dec64(span.end_time),
            kind              = 2,
            attributes        = {},
        }

        table.insert(storage_spans_otlp, span_otlp)
    end

    local otlp_json = {
        resourceSpans = {
            {
                resource = {
                    attributes = {
                        {
                            key = "service.name",
                            value = {stringValue = opts.service_name},
                        },
                    },
                },
                scopeSpans = {
                    {
                        scope = {
                            name = opts.scope_name,
                            version = opts.scope_version,
                            attributes = {},
                        },
                        spans = storage_spans_otlp,
                    },
                },
            },
        },
    }
    return json.encode(otlp_json)
end

local function get_current_span()
    local trace_id = trace_id_string(fiber._internal.get_trace_id(fiber.self()))
    return current_span_by_fiber[trace_id]
end

return {
    call_span = call_span,
    on_span_end = on_span_end,
    set_trace_probability = set_trace_probability,
    get_trace_probability = get_trace_probability,
    convert_otlp = convert_otlp,
    get_current_span = get_current_span,
}
