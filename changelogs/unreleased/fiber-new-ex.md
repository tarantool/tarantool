## feature/lua

* Added `fiber.new_ex(opts, function, ...)`, the extended variant of
  `fiber.new(function, ...)`, with the ability to pass a custom fiber stack
  size in `opts.stack_size`.
