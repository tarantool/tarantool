local environ--[[@lsp:environ_ret]] = os.environ()
local environ_fn--[[@lsp:environ_fn]] = os.environ
local setenv_fn--[[@lsp:setenv_fn]] = os.setenv
local date_str--[[@lsp:date_str]] = os.date('%Y')
local date_tbl--[[@lsp:date_tbl]] = os.date('*t')
local time--[[@lsp:time]] = os.time()
local clock--[[@lsp:clock]] = os.clock()
local execute_fn--[[@lsp:execute_fn]] = os.execute
local getenv_fn--[[@lsp:getenv_fn]] = os.getenv
local exit_fn--[[@lsp:exit_fn]] = os.exit
local difftime_fn--[[@lsp:difftime_fn]] = os.difftime
local rename_fn--[[@lsp:rename_fn]] = os.rename
local remove_fn--[[@lsp:remove_fn]] = os.remove
local tmpname_fn--[[@lsp:tmpname_fn]] = os.tmpname
local setlocale_fn--[[@lsp:setlocale_fn]] = os.setlocale
-- The global `os.time` resolves to the built-in stdlib definition, so
-- check the module-level signature (Partial<os.date_table>) via require.
local os_module = require('os')
local time_fn--[[@lsp:time_fn]] = os_module.time
os.--[[@lsp:fields]]
