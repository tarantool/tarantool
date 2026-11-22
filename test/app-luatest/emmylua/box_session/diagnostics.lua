---@type box.session
local session = {}
local ok, err = session.push('message')
if err ~= nil then
    local _code = err.code
    local _type = err.type
    local _message = err.message
end
return ok, err
