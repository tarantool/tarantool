local ssl_certificate = require('internal.ssl_certificate')

-- The checker requires declarative configuration. Callbacks return a
-- list of non-empty file paths, or {} when no files are in use.
return {
    register = function(name, callback)
        return ssl_certificate.get_process_checker().register(name, callback)
    end,
    unregister = function(name)
        return ssl_certificate.get_process_checker().unregister(name)
    end,
}
