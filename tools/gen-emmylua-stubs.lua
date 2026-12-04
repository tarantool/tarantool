-- Export EmmyLua annotations from Lua sources into a stub file.
--
-- Usage:
--
--   luajit gen-emmylua-stubs.lua --out <file> [--return <name>] <input.lua>...
--
-- For every input file the annotating comments ('---@...')
-- together with the bodyless declarations they annotate are
-- collected and written as a single ---@meta file into <file>.
-- When --return is given, the stub ends with `return <name>`, so
-- that require() resolves the module value in a workspace that
-- contains only the generated stubs. The name must be declared by
-- one of the extracted annotation blocks.
-- The set of directives and the rules of associating a comment
-- block with a declaration follow the EmmyLua parser used by
-- emmylua_doc_cli.

local CODE_ONLY = {
    cast = true,
    diagnostic = true,
}

local TYPE_TAGS = {
    class = true,
    enum = true,
}

-- `---@type T` on a table declaration or on a top-level `return { ... }`
-- makes the declaration usable as a module value. Other `---@type`
-- annotations (scalars, locals without a table literal) are emitted as
-- comments only.
local VALUE_TAGS = {
    type = true,
}

local FUNCTION_TAGS = {
    async = true,
    generic = true,
    nodiscard = true,
    overload = true,
    param = true,
    return_overload = true,
    -- `return` is a reserved keyword in Lua and cannot be used as
    -- name.
    ['return'] = true,
    vararg = true,
}

local NON_PUBLIC = {
    private = true,
    protected = true,
    package = true,
}

local function fail(fmt, ...)
    io.stderr:write('gen-emmylua-stubs: ' .. string.format(fmt, ...) .. '\n')
    os.exit(1)
end

local function parse_args(argv)
    local args = {files = {}}
    local i = 1
    while i <= #argv do
        local arg = argv[i]
        if arg == '--out' then
            i = i + 1
            args.out = argv[i]
        elseif arg == '--return' then
            i = i + 1
            if argv[i] == nil then
                fail('--return requires a name')
            end
            args.return_name = argv[i]
        elseif arg:sub(1, 2) == '--' then
            fail("unknown option '%s'", arg)
        else
            table.insert(args.files, arg)
        end
        i = i + 1
    end
    if args.out == nil then
        fail('--out is required')
    end
    if args.return_name == '' then
        fail('--return requires a name')
    end
    if #args.files == 0 then
        fail('no input files')
    end
    return args
end

local function read_file(path)
    local file, err = io.open(path, 'r')
    if file == nil then
        fail("cannot open '%s': %s", path, err)
    end
    assert(file)
    local content = file:read('*a')
    file:close()
    return content
end

local function split_lines(content)
    content = content:gsub('\r\n', '\n'):gsub('\r', '\n')
    local lines = {}
    local pos = 1
    while true do
        local nl = content:find('\n', pos, true)
        if nl == nil then
            break
        end
        table.insert(lines, content:sub(pos, nl - 1))
        pos = nl + 1
    end
    table.insert(lines, content:sub(pos))
    return lines
end

local function directive_name(line)
    return line:match('^%s*%-%-%-@([%a_][%w_]*)')
end

local function strip(line)
    return (line:gsub('^%s+', ''):gsub('%s+$', ''))
end

-- The first statement after the annotation block, skipping blank
-- lines and other comments. Return its text and the line index.
local function find_statement(lines, first)
    for i = first, #lines do
        local line = strip(lines[i])
        if line ~= '' and line:sub(1, 2) ~= '--' then
            return line, i
        end
    end
    return nil
end

-- The position of the parenthesis closing the one that starts the
-- argument list, taking nested parentheses into account.
local function find_closing_paren(text)
    local depth = 1
    for i = 1, #text do
        local char = text:sub(i, i)
        if char == '(' then
            depth = depth + 1
        elseif char == ')' then
            depth = depth - 1
            if depth == 0 then
                return i
            end
        end
    end
    return nil
end

local function collect_arguments(lines, index, rest)
    local text = rest
    local i = index
    while true do
        local close = find_closing_paren(text)
        if close ~= nil then
            return (text:sub(1, close - 1)
                :gsub('%s+', ' ')
                :gsub('^%s+', '')
                :gsub('%s+$', ''))
        end
        i = i + 1
        if i > #lines then
            return nil
        end
        text = text .. ' ' .. lines[i]
    end
end

local function class_field(line)
    local name, typ = line:match('^%-%-%-@field%s+([%w_]+)%s+(.+)$')
    if name == nil then
        return nil
    end
    return name, strip(typ)
end

local function split_top_level(text)
    local parts = {}
    local depth = 0
    local start = 1
    for i = 1, #text do
        local char = text:sub(i, i)
        if char == '<' or char == '{' or char == '(' or char == '[' then
            depth = depth + 1
        elseif char == '>' or char == '}' or char == ')' or char == ']' then
            depth = depth - 1
        elseif char == ',' and depth == 0 then
            table.insert(parts, strip(text:sub(start, i - 1)))
            start = i + 1
        end
    end
    table.insert(parts, strip(text:sub(start)))
    return parts
end

local function parse_argument(arg)
    if arg:match('^%.%.%.') then
        return '...', arg:match('^%.%.%.%s*:%s*(.+)$') or 'any', false
    end
    local name, optional, typ =
        arg:match('^([%w_]+)(%??)%s*:%s*(.+)$')
    if name == nil then
        name, optional = arg:match('^([%w_]+)(%??)$')
        typ = 'any'
    end
    if name == nil then
        name = arg
        optional = ''
        typ = 'any'
    end
    return name, typ, optional == '?'
end

-- Return the change of the bracket nesting depth for a type expression.
local function type_balance(text)
    local depth = 0
    for char in text:gmatch('[%(%)%[%]{}]') do
        if char == '(' or char == '[' or char == '{' then
            depth = depth + 1
        else
            depth = depth - 1
        end
    end
    return depth
end

-- Split a function type into its parameter list and the return type.
-- The parameter list is delimited by the matching closing parenthesis,
-- so nested function types are handled correctly.
local function split_fun_type(typ)
    local open = typ:find('(', 1, true)
    if open == nil then
        return nil
    end
    local depth = 0
    local close = nil
    for i = open, #typ do
        local char = typ:sub(i, i)
        if char == '(' then
            depth = depth + 1
        elseif char == ')' then
            depth = depth - 1
            if depth == 0 then
                close = i
                break
            end
        end
    end
    if close == nil then
        return nil
    end
    local args = strip(typ:sub(open + 1, close - 1))
    local ret = typ:sub(close + 1):match('^%s*:%s*(.*)$')
    if ret == nil then
        return nil
    end
    return args, strip(ret)
end

-- Return true for a character that continues a type expression across
-- a space: a union/intersection operator, a separator, or the start of
-- a table/array/function type.
local function is_type_continuation(char)
    return char == '|' or char == '&' or char == ':' or char == ',' or
           char == '<' or char == '['
end

-- Split a type expression from a trailing free-form description. A type
-- may contain spaces inside brackets and around union operators, so
-- only a top-level space that is neither preceded nor followed by a
-- type continuation separates the type from the description.
local function split_type_description(text)
    local text = strip(text)
    local depth = 0
    for i = 1, #text do
        local char = text:sub(i, i)
        if char == '<' or char == '{' or char == '(' or char == '[' then
            depth = depth + 1
        elseif char == '>' or char == '}' or char == ')' or char == ']' then
            depth = depth - 1
        elseif depth == 0 and char:match('%s') then
            local rest = strip(text:sub(i + 1))
            local prev = text:sub(1, i - 1):match('(%S)%s*$')
            local next_char = rest:sub(1, 1)
            if prev ~= nil and next_char ~= '' and
                    not is_type_continuation(prev) and
                    not is_type_continuation(next_char) then
                return strip(text:sub(1, i - 1)), rest
            end
        end
    end
    return text, ''
end

-- Emit function fields of the module class as module functions. The
-- class itself stays for the type page, while the module page gets
-- all the functions.
local function emit_class_functions(lines, module_name, names, body)
    local first = true
    local function emit_field(field)
        if field == nil then
            return
        end
        local full_name = module_name .. '.' .. field.name
        if names[full_name] ~= nil then
            return
        end
        if first then
            table.insert(body, '')
            first = false
        end
        local args, ret = split_fun_type(field.typ)
        local ret_type, ret_desc = '', ''
        if ret ~= nil then
            ret_type, ret_desc = split_type_description(ret)
        end
        if ret_desc ~= '' then
            table.insert(body, '---' .. ret_desc)
        end
        for _, doc in ipairs(field.docs) do
            table.insert(body, doc)
        end
        if args ~= nil then
            local arguments = {}
            for _, arg in ipairs(split_top_level(args)) do
                if arg ~= '' then
                    local arg_name, arg_type, optional = parse_argument(arg)
                    table.insert(arguments, arg_name)
                    table.insert(body, '---@param ' .. arg_name ..
                                 (optional and '?' or '') .. ' ' .. arg_type)
                end
            end
            for _, result in ipairs(split_top_level(ret_type)) do
                if result ~= '' then
                    table.insert(body, '---@return ' .. result)
                end
            end
            table.insert(body, 'function ' .. full_name .. '(' ..
                         table.concat(arguments, ', ') .. ') end')
        else
            table.insert(body, '---@type ' .. field.typ)
            table.insert(body, full_name .. ' = {}')
        end
        table.insert(body, '')
        names[full_name] = true
    end

    local current = nil
    local pending_docs = {}
    local in_fence = false
    local i = 1
    while i <= #lines do
        local line = lines[i]
        local name, typ = class_field(line)
        if name ~= nil then
            if typ:sub(1, 3) == 'fun' and type_balance(typ) > 0 then
                local depth = type_balance(typ)
                while depth > 0 and i < #lines do
                    i = i + 1
                    local continuation =
                        strip(lines[i]:gsub('^%-%-%-%s*', ''))
                    typ = typ .. ' ' .. continuation
                    depth = depth + type_balance(continuation)
                end
            end
            emit_field(current)
            current = {name = name, typ = typ, docs = pending_docs}
            pending_docs = {}
        elseif line:sub(1, 3) == '---' and
                not line:match('^%-%-%-@') then
            local text = line:sub(4)
            if text:match('^```') or text:match('^~~~') then
                in_fence = not in_fence
                table.insert(pending_docs, line)
            elseif in_fence then
                table.insert(pending_docs, line)
            elseif current ~= nil and line:match('^%-%-%-    ') ~= nil then
                table.insert(current.docs, line)
            else
                table.insert(pending_docs, line)
            end
        end
        i = i + 1
    end
    emit_field(current)
end

local function emit_type(statement, declared, body, class_name,
                         return_name)
    local name = statement:match('^local%s+([%a_][%w_]*)%s*=')
    if name ~= nil and
            (class_name == nil or name == class_name or name == return_name) and
            not declared[name] then
        table.insert(body, 'local ' .. name .. ' = {}')
        declared[name] = true
    end
end

-- Return the change of the table nesting depth for a line. Braces in
-- comments and strings are ignored. `state` keeps the state of a
-- multi-line string between calls.
local function brace_delta(line, state)
    local delta = 0
    local i = 1
    while i <= #line do
        if state.quote ~= nil then
            if state.quote == 'long' then
                if line:sub(i, i + #state.close - 1) == state.close then
                    i = i + #state.close
                    state.quote = nil
                else
                    i = i + 1
                end
            else
                local char = line:sub(i, i)
                if char == '\\' then
                    i = i + 2
                elseif char == state.quote then
                    state.quote = nil
                    i = i + 1
                else
                    i = i + 1
                end
            end
        else
            local char = line:sub(i, i)
            if char == '-' and line:sub(i + 1, i + 1) == '-' then
                break
            elseif char == '"' or char == "'" then
                state.quote = char
                i = i + 1
            elseif char == '[' then
                local eq = line:sub(i):match('^%[(=*)%[')
                if eq ~= nil then
                    state.quote = 'long'
                    state.close = ']' .. eq .. ']'
                    i = i + #eq + 2
                else
                    i = i + 1
                end
            elseif char == '{' then
                delta = delta + 1
                i = i + 1
            elseif char == '}' then
                delta = delta - 1
                i = i + 1
            else
                i = i + 1
            end
        end
    end
    return delta
end

-- The lines of a table constructor that starts at `index`, up to the
-- closing brace, taking nested tables into account.
local function collect_table(lines, index)
    local depth = 0
    local collected = {}
    local state = {}
    for i = index, #lines do
        table.insert(collected, lines[i])
        depth = depth + brace_delta(lines[i], state)
        if depth == 0 then
            return collected
        end
    end
    return nil
end

-- Identifiers used as values in a table constructor of the form
-- `return { name = value, ... }` or `local x = { name = value, ... }`,
-- or nil when the table has another shape. Only such tables can be
-- emitted as is, because the stub does not declare the names used by
-- arbitrary expressions.
local function simple_table_values(lines)
    local values = {}
    for i, line in ipairs(lines) do
        if i == 1 then
            line = line:gsub('^[^{]*{', '')
        end
        if i == #lines then
            line = line:gsub('}%s*$', '')
        end
        line = strip(line)
        if line ~= '' and line:sub(1, 2) ~= '--' then
            local value =
                line:match('^[%a_][%w_]*%s*=%s*([%a_][%w_]*)%s*,?$')
            if value == nil then
                return nil
            end
            table.insert(values, value)
        end
    end
    return values
end

-- Emit a table constructor that holds the module value under `name`.
-- The members are kept when all the values they reference are declared
-- in the stub, so that emmylua_doc_cli, which builds the module page
-- from the type of the module value, lists them. Otherwise fall back to
-- an empty table. Return whether the members were emitted.
local function emit_table(lines, index, declared, names, body, name)
    local table_lines = collect_table(lines, index)
    local values = table_lines ~= nil and
        simple_table_values(table_lines) or nil
    if values ~= nil then
        for _, value in ipairs(values) do
            if not declared[value] and not names[value] then
                values = nil
                break
            end
        end
    end
    if values ~= nil then
        for _, line in ipairs(table_lines) do
            table.insert(body, line)
        end
        declared[name] = true
        return true
    end
    table.insert(body, 'local ' .. name .. ' = {}')
    declared[name] = true
    return false
end

-- Emit a `---@type` annotated declaration. For a module value, that is
-- a top-level `return { ... }`, the table is emitted as is. An assignment
-- to a table field is emitted as a field declaration. Return whether the
-- module value was emitted as is.
local function emit_value(
    lines, index, statement, declared, names, roots, order, body,
    return_name)
    local name = statement:match('^local%s+([%a_][%w_]*)%s*=%s*{')
    if name ~= nil then
        if not declared[name] then
            table.insert(body, 'local ' .. name .. ' = {}')
            declared[name] = true
        end
        return false
    end
    local target = statement:match(
        '^([%a_][%w_]*%.[%w_%.]*)%s*=')
    if target ~= nil then
        local root = target:match('^([%a_][%w_]*)')
        if root ~= nil and not declared[root] and not roots[root] then
            roots[root] = true
            table.insert(order, root)
        end
        table.insert(body, target .. ' = nil')
        return false
    end
    if return_name == nil or not statement:match('^return%s*{') then
        return false
    end
    if declared[return_name] then
        return false
    end
    return emit_table(lines, index, declared, names, body, return_name)
end

local function emit_function(
    lines, index, statement, declared, names, roots, order, body)
    local name, rest =
        statement:match('^local%s+function%s+([%w_%.%:]+)%s*%((.*)$')
    local prefix = name ~= nil and 'local function' or nil
    if name == nil then
        name, rest = statement:match('^function%s+([%w_%.%:]+)%s*%((.*)$')
        prefix = name ~= nil and 'function' or nil
    end
    if name == nil then
        name, rest = statement:match('^([%w_%.%:]+)%s*=%s*function%s*%((.*)$')
        prefix = name ~= nil and 'function' or nil
    end
    if name == nil then
        return
    end

    local arguments = collect_arguments(lines, index, rest)
    if arguments == nil then
        return
    end
    table.insert(body, prefix .. ' ' .. name .. '(' .. arguments .. ') end')
    names[name] = true

    if prefix ~= 'local function' then
        local root = name:match('^([%w_]+)[%.:]')
        if root ~= nil and not declared[root] and not roots[root] then
            roots[root] = true
            table.insert(order, root)
        end
    end
end

local function generate(out_file, files, return_name)
    local body = {}
    local declared = {}
    local names = {}
    local roots = {}
    local order = {}
    local return_emitted = false
    local module_class_lines = nil
    local module_docs = nil

    for _, path in ipairs(files) do
        local lines = split_lines(read_file(path))
        local nlines = #lines
        local i = 1
        while i <= nlines do
            if strip(lines[i]):sub(1, 3) ~= '---' then
                i = i + 1
            else
                local directives = {}
                local j = i
                while j <= nlines and strip(lines[j]):sub(1, 3) == '---' do
                    local name = directive_name(lines[j])
                    if name ~= nil then
                        table.insert(directives, name)
                    end
                    j = j + 1
                end

                local has_dir = #directives > 0
                local code_only = has_dir
                local has_type = false
                local has_value = false
                local has_function = false
                local visible = true
                for _, name in ipairs(directives) do
                    if not CODE_ONLY[name] then
                        code_only = false
                    end
                    if TYPE_TAGS[name] then
                        has_type = true
                    end
                    if VALUE_TAGS[name] then
                        has_value = true
                    end
                    if FUNCTION_TAGS[name] then
                        has_function = true
                    end
                    if NON_PUBLIC[name] then
                        visible = false
                    end
                end

                local statement, statement_index = find_statement(lines, j)
                local is_module_table =
                    return_name ~= nil and statement ~= nil and
                    statement_index == j and
                    (statement:match('^local%s+' .. return_name ..
                                     '%s*=%s*{') ~= nil or
                     statement:match('^' .. return_name ..
                                     '%s*=%s*{') ~= nil)
                if has_dir and not code_only then
                    if visible then
                        local class_name = nil
                        local module_type_index = nil
                        for k = i, j - 1 do
                            class_name = lines[k]:match(
                                '^%-%-%-@class%s+([%w_%.]+)')
                            if class_name ~= nil then
                                local class_docs = {}
                                for m = i, k - 1 do
                                    table.insert(class_docs, lines[m])
                                end
                                if class_name == return_name then
                                    module_class_lines = {}
                                    module_type_index = nil
                                    for m = k, j - 1 do
                                        table.insert(module_class_lines,
                                                     lines[m])
                                        local typ = lines[m]:match(
                                            '^%-%-%-@type%s+([%w_%.]+)%s*$')
                                        if typ == return_name then
                                            module_type_index = m
                                        end
                                    end
                                    module_docs = class_docs
                                    if not is_module_table and
                                            not declared[return_name] and
                                            not roots[return_name] then
                                        roots[return_name] = true
                                        table.insert(order, return_name)
                                        declared[return_name] = true
                                    end
                                end
                                break
                            end
                        end
                        for k = i, j - 1 do
                            if k ~= module_type_index then
                                table.insert(body, lines[k])
                            end
                        end

                        if statement ~= nil then
                            if is_module_table and
                                    class_name == return_name then
                                emit_table(lines, statement_index, declared,
                                           names, body, return_name)
                            elseif has_type then
                                local class_name
                                for k = i, j - 1 do
                                    class_name = class_name or lines[k]:match(
                                        '^%-%-%-@class%s+([%w_%.]+)')
                                end
                                emit_type(statement, declared, body, class_name,
                                          return_name)
                                local is_module_value =
                                    class_name ~= nil and
                                    class_name == return_name and
                                    statement:match('^local%s+' ..
                                        return_name .. '%s*=') ~= nil
                                if is_module_value then
                                    emit_class_functions(module_class_lines,
                                                         return_name,
                                                         names, body)
                                end
                            elseif has_function then
                                emit_function(lines, statement_index,
                                              statement, declared, names,
                                              roots, order, body)
                            elseif has_value then
                                return_emitted = emit_value(
                                    lines, statement_index, statement,
                                    declared, names, roots, order, body,
                                    return_name)
                            end
                        end

                        table.insert(body, '')
                    end
                elseif code_only then
                    -- Keep a cast that retypes a declared value, for
                    -- example the module value, so the stub preserves
                    -- the type that makes the value callable.
                    local cast_name = nil
                    for k = i, j - 1 do
                        cast_name = lines[k]:match(
                            '^%-%-%-@cast%s+([%a_][%w_]*)%s+')
                        if cast_name ~= nil then
                            break
                        end
                    end
                    if cast_name ~= nil and
                            (declared[cast_name] or roots[cast_name]) then
                        for k = i, j - 1 do
                            table.insert(body, lines[k])
                        end
                        table.insert(body, '')
                    end
                elseif not has_dir and return_name ~= nil and
                        statement ~= nil and
                        (statement:match('^local%s+' .. return_name ..
                                         '%s*=%s*{') ~= nil or
                         statement:match('^' .. return_name ..
                                         '%s*=%s*{') ~= nil) then
                    -- A prose-only block above the module value is a
                    -- part of its documentation.
                    for k = i, j - 1 do
                        table.insert(body, lines[k])
                    end
                    emit_table(lines, statement_index, declared, names,
                               body, return_name)
                    table.insert(body, '')
                end

                i = j
            end
        end
    end

    if return_name ~= nil and not return_emitted and
            not declared[return_name] and not roots[return_name] then
        fail("return name '%s' is not declared in the stub", return_name)
    end

    local out = {
        '---@meta',
        '-- Auto-generated by tools/gen-emmylua-stubs.lua. Do not edit.',
    }
    if #order > 0 then
        table.insert(out, '')
        for _, root in ipairs(order) do
            if root == return_name and module_docs ~= nil then
                for _, line in ipairs(module_docs) do
                    table.insert(out, line)
                end
            end
            table.insert(out, 'local ' .. root .. ' = {}')
        end
    end
    table.insert(out, '')
    for _, line in ipairs(body) do
        table.insert(out, line)
    end
    if return_name ~= nil and not return_emitted then
        if out[#out] ~= '' then
            table.insert(out, '')
        end
        table.insert(out, 'return ' .. return_name)
    end

    local file, err = io.open(out_file, 'w')
    if file == nil then
        fail("cannot write '%s': %s", out_file, err)
    end
    assert(file)
    file:write(table.concat(out, '\n'))
    file:write('\n')
    file:close()
end

local args = parse_args(arg)
generate(args.out, args.files, args.return_name)
