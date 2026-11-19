local function is_coordinator_selector(name)
    return name == 'failover' or name:startswith('failover.')
end

local function instance_selectors(values)
    if values == nil then
        return {}
    end

    local result = {}
    for _, value in ipairs(values) do
        if not is_coordinator_selector(value) then
            table.insert(result, value)
        end
    end
    return result
end

local function normalize(include, exclude)
    local normalized_include = instance_selectors(include)
    -- Coordinator-only selection must not disable database metrics, but an
    -- explicitly empty include must keep its usual meaning.
    if include == nil or (#include > 0 and #normalized_include == 0) then
        normalized_include = {'all'}
    end
    return normalized_include, instance_selectors(exclude)
end

return {
    is_coordinator_selector = is_coordinator_selector,
    normalize = normalize,
}
