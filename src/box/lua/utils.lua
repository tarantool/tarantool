local ffi = require('ffi')
local msgpack = require('msgpack')

ffi.cdef([[
    size_t
    box_region_used(void);
    void
    box_region_truncate(size_t size);

    struct port {
        const struct port_vtab *vtab;
        char pad[74];
    };

    enum port_c_entry_type {
        PORT_C_ENTRY_UNKNOWN,
        PORT_C_ENTRY_NULL,
        PORT_C_ENTRY_DOUBLE,
        PORT_C_ENTRY_TUPLE,
        PORT_C_ENTRY_STR,
        PORT_C_ENTRY_BOOL,
        PORT_C_ENTRY_MP,
        PORT_C_ENTRY_MP_OBJECT,
        PORT_C_ENTRY_MP_ITERABLE,
    };

    struct port_c_iterator;

    typedef void
    (*port_c_iterator_create_f)(void *data, struct port_c_iterator *it);

    struct port_c_iterable {
        port_c_iterator_create_f iterator_create;
        void *data;
    };

    struct port_c_entry {
        struct port_c_entry *next;
        enum port_c_entry_type type;
        union {
            double number;
            struct tuple *tuple;
            bool boolean;
            struct {
                const char *data;
                uint32_t size;
            } str;
            struct {
                const char *data;
                uint32_t size;
                union {
                    struct tuple_format *mp_format;
                    struct mp_ctx *mp_ctx;
                };
            } mp;
            struct port_c_iterable iterable;
        };
    };

    struct port_c {
        const struct port_vtab *vtab;
        struct port_c_entry *first;
        struct port_c_entry *last;
        struct port_c_entry first_entry;
        int size;
    };

    void
    port_destroy(struct port *port);
]])

-- performance fixup for hot functions
local is_tuple = box.tuple.is
assert(is_tuple ~= nil)

box.NULL = msgpack.NULL

-- Helper function to check space:method() usage
local function check_space_arg(space, method, level)
    if type(space) ~= 'table' or (space.id == nil and space.name == nil) then
        local fmt = 'Use space:%s(...) instead of space.%s(...)'
        box.error(box.error.ILLEGAL_PARAMS, string.format(fmt, method, method),
                  level and level + 1)
    end
end
box.internal.check_space_arg = check_space_arg

-- Helper function to check index:method() usage
local function check_index_arg(index, method, level)
    if type(index) ~= 'table' or (index.id == nil and index.name == nil) then
        local fmt = 'Use index:%s(...) instead of index.%s(...)'
        box.error(box.error.ILLEGAL_PARAMS, string.format(fmt, method, method),
                  level and level + 1)
    end
end
box.internal.check_index_arg = check_index_arg

-- Helper function to check that space have primary key and return it
local function check_primary_index(space, level)
    local pk = space.index[0]
    if pk == nil then
        box.error(box.error.NO_SUCH_INDEX_ID, 0, space.name,
                  level and level + 1)
    end
    return pk
end
box.internal.check_primary_index = check_primary_index

box.index = {
    EQ = 0,
    REQ = 1,
    ALL = 2,
    LT = 3,
    LE = 4,
    GE = 5,
    GT = 6,
    BITS_ALL_SET = 7,
    BITS_ANY_SET = 8,
    BITS_ALL_NOT_SET = 9,
    OVERLAPS = 10,
    NEIGHBOR = 11,
    NP = 12,
    PP = 13,
}

box.index.FORWARD_INCLUSIVE = box.index.GE
box.index.FORWARD_EXCLUSIVE = box.index.GT
box.index.REVERSE_INCLUSIVE = box.index.LE
box.index.REVERSE_EXCLUSIVE = box.index.LT

local function check_iterator_type(opts, key_is_nil, level)
    local opts_type = type(opts)
    if opts ~= nil and opts_type ~= "table" and opts_type ~= "string" and
            opts_type ~= "number" then
        box.error(box.error.ITERATOR_TYPE, opts, level and level + 1)
    end

    local itype
    local iterator = opts_type == "table" and opts.iterator
    if iterator then
        if type(iterator) == "number" then
            itype = iterator
        elseif type(iterator) == "string" then
            itype = box.index[string.upper(iterator)]
            if itype == nil then
                box.error(box.error.ITERATOR_TYPE, iterator,
                          level and level + 1)
            end
        else
            box.error(box.error.ITERATOR_TYPE, tostring(iterator),
                      level and level + 1)
        end
    elseif opts_type == "number" then
        itype = opts
    elseif opts_type == "string" then
        itype = box.index[string.upper(opts)]
        if itype == nil then
            box.error(box.error.ITERATOR_TYPE, opts, level and level + 1)
        end
    else
        -- Use ALL for {} and nil keys and EQ for other keys
        itype = key_is_nil and box.index.ALL or box.index.EQ
    end
    return itype
end
box.internal.check_iterator_type = check_iterator_type

local function check_pairs_opts(opts, key_is_nil, level)
    local iterator = check_iterator_type(opts, key_is_nil, level and level + 1)
    local offset = 0
    local after = nil
    if opts ~= nil and type(opts) == "table" then
        if opts.offset ~= nil then
            offset = opts.offset
        end
        if opts.after ~= nil then
            after = opts.after
            if after ~= nil and type(after) ~= "string" and
                    type(after) ~= "table" and not is_tuple(after) then
                box.error(box.error.ITERATOR_POSITION, level and level + 1)
            end
        end
    end
    return iterator, after, offset
end
box.internal.check_pairs_opts = check_pairs_opts

local function check_vector_limit(limit, level)
    if limit == nil then
        box.error(box.error.UNSUPPORTED, 'VECTOR index',
                  'searches without a limit', level + 1)
    end
    if type(limit) ~= 'number' or limit % 1 ~= 0 or limit < 0 or
       limit > 4294967295 then
        box.error(box.error.ILLEGAL_PARAMS,
                  'limit must be an unsigned 32-bit integer', level + 1)
    end
    if limit > 1024 then
        box.error(box.error.UNSUPPORTED, 'VECTOR index', 'limits above 1024',
                  level + 1)
    end
    return limit
end
box.internal.check_vector_limit = check_vector_limit

local function check_vector_select_limit(opts, level)
    local limit
    if type(opts) == 'table' then
        limit = opts.limit
    end
    check_vector_limit(limit, level + 1)
    for name in pairs(opts) do
        if name ~= 'iterator' and name ~= 'limit' then
            box.error(box.error.UNSUPPORTED, 'VECTOR index',
                      "select option '" .. tostring(name) .. "'", level + 1)
        end
    end
    return limit
end

local function check_select_opts(opts, key_is_nil, level, is_vector_read_view)
    local offset = 0
    local limit = 4294967295
    local iterator = check_iterator_type(opts, key_is_nil,
                                         level and level + 1)
    if is_vector_read_view then
        if iterator % 1 ~= 0 or iterator < box.index.EQ or
           iterator > box.index.PP then
            box.error(box.error.ITERATOR_TYPE, tostring(iterator), level + 1)
        end
        if iterator == box.index.NEIGHBOR then
            limit = check_vector_select_limit(opts, level + 1)
            return iterator, 0, limit, nil, false
        end
    end
    local after = nil
    local fetch_pos = false
    if opts ~= nil and type(opts) == "table" then
        if opts.offset ~= nil then
            offset = opts.offset
        end
        local requested_limit = opts.limit
        if requested_limit ~= nil then
            limit = requested_limit
        end
        if opts.after ~= nil then
            after = opts.after
            if type(after) ~= "string" and type(after) ~= "table" and
                    not is_tuple(after) then
                box.error(box.error.ITERATOR_POSITION, level and level + 1)
            end
        end
        if opts.fetch_pos ~= nil then
            fetch_pos = opts.fetch_pos
        end
    end
    return iterator, offset, limit, after, fetch_pos
end
box.internal.check_select_opts = check_select_opts

local function check_vector_select_opts(opts, level)
    level = level and level + 1 or 3
    local iterator = check_iterator_type(opts, false, level)
    local limit = check_vector_select_limit(opts, level)
    if iterator ~= box.index.NEIGHBOR then
        box.error(box.error.UNSUPPORTED, 'VECTOR index',
                  'select() with this iterator', level)
    end
    return box.index.NEIGHBOR, 0, limit, nil, false
end
box.internal.check_vector_select_opts = check_vector_select_opts

-- Public isolation level map string -> number.
box.txn_isolation_level = {
    ['default'] = 0,
    ['DEFAULT'] = 0,
    ['read-committed'] = 1,
    ['READ_COMMITTED'] = 1,
    ['read-confirmed'] = 2,
    ['READ_CONFIRMED'] = 2,
    ['best-effort'] = 3,
    ['BEST_EFFORT'] = 3,
    ['linearizable'] = 4,
    ['LINEARIZABLE'] = 4,
}

-- Create private isolation level map anything-correct -> number.
local function create_txn_isolation_level_map()
    local res = {}
    for k,v in pairs(box.txn_isolation_level) do
        res[k] = v
        res[v] = v
    end
    return res
end

-- Private isolation level map anything-correct -> number.
local txn_isolation_level_map = create_txn_isolation_level_map()
box.internal.txn_isolation_level_map = txn_isolation_level_map

-- Convert to numeric the value of txn isolation level, raise if failed.
local function normalize_txn_isolation_level(txn_isolation, level)
    txn_isolation = txn_isolation_level_map[txn_isolation]
    if txn_isolation == nil then
        box.error(box.error.ILLEGAL_PARAMS,
                  "txn_isolation must be one of box.txn_isolation_level" ..
                  " (keys or values)", level and level + 1)
    end
    return txn_isolation
end
box.internal.normalize_txn_isolation_level = normalize_txn_isolation_level
