local http = require('http.client')
local client = http.new()
local io = client:get('https://example.com', {chunked = true})
local _ = io.read
