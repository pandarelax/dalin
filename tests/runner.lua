-- Focused spec runner. Auto-discovers tests/specs/*_spec.lua.

local H = require("tests.helpers")

local M = {}

local function usage()
  return table.concat({
    "usage: nvim --clean --headless -l tests/run.lua [--filter <substring>] [--list]",
  }, "\n")
end

function M.parse_args(argv)
  local opts = { filter = nil, list = false }
  local index = 1
  while index <= #argv do
    local arg = argv[index]
    if arg == "--filter" then
      local value = argv[index + 1]
      if value == nil or value == "" then
        return nil, "--filter requires a value"
      end
      if opts.filter ~= nil then
        return nil, "--filter was provided more than once"
      end
      opts.filter = value
      index = index + 2
    elseif arg == "--list" then
      opts.list = true
      index = index + 1
    elseif arg == "-h" or arg == "--help" then
      return nil, usage()
    else
      return nil, ("unknown argument: %s\n%s"):format(arg, usage())
    end
  end
  return opts
end

local function normalize_cases(loaded, source)
  local cases = {}
  if type(loaded) ~= "table" then
    return nil, source .. ": spec file must return a list or map of cases"
  end
  if loaded[1] ~= nil then
    for _, case in ipairs(loaded) do
      cases[#cases + 1] = case
    end
  else
    local names = vim.tbl_keys(loaded)
    table.sort(names)
    for _, name in ipairs(names) do
      local value = loaded[name]
      if type(value) == "function" then
        cases[#cases + 1] = { name = name, run = value }
      else
        cases[#cases + 1] = value
      end
    end
  end
  for _, case in ipairs(cases) do
    if type(case) ~= "table" then
      return nil, source .. ": case must be a table"
    end
    if type(case.name) ~= "string" or case.name == "" then
      return nil, source .. ": case.name must be a non-empty string"
    end
    if type(case.run) ~= "function" then
      case.run = case.fn
    end
    if type(case.run) ~= "function" then
      return nil, source .. ": case.run must be a function"
    end
    case.source = source
  end
  return cases
end

function M.discover()
  local specs_dir = H.plugin_root .. "/tests/specs"
  if vim.fn.isdirectory(specs_dir) ~= 1 then
    return {}, nil
  end
  local names = vim.fn.readdir(specs_dir)
  table.sort(names)
  local cases = {}
  for _, name in ipairs(names) do
    if name:match("_spec%.lua$") then
      local path = specs_dir .. "/" .. name
      local ok, loaded = pcall(dofile, path)
      if not ok then
        return nil, ("failed to load %s: %s"):format(path, tostring(loaded))
      end
      local normalized, err = normalize_cases(loaded, name)
      if not normalized then
        return nil, err
      end
      for _, case in ipairs(normalized) do
        cases[#cases + 1] = case
      end
    end
  end
  return cases, nil
end

function M.filter_cases(cases, opts)
  if not opts.filter then
    return cases
  end
  local needle = opts.filter:lower()
  local selected = {}
  for _, case in ipairs(cases) do
    local haystack = (case.name .. " " .. (case.source or "")):lower()
    if haystack:find(needle, 1, true) ~= nil then
      selected[#selected + 1] = case
    end
  end
  return selected
end

local function label(case)
  return ("%s (%s)"):format(case.name, case.source or "direct")
end

function M.run_cases(cases)
  if #cases == 0 then
    print("0 cases discovered")
    return 0
  end
  local passed, failed = 0, 0
  for _, case in ipairs(cases) do
    local ctx = H.context(case)
    local ok, err = xpcall(function()
      case.run(ctx)
    end, debug.traceback)
    pcall(H.cleanup)
    if ok then
      passed = passed + 1
      print("ok - " .. label(case))
    else
      failed = failed + 1
      print("FAIL - " .. label(case))
      print(tostring(err))
    end
  end
  print(("%d passed, %d failed"):format(passed, failed))
  return failed == 0 and 0 or 1
end

function M.list_cases(cases)
  for _, case in ipairs(cases) do
    print(label(case))
  end
  print(("%d cases discovered"):format(#cases))
end

function M.main(argv)
  local opts, err = M.parse_args(argv or {})
  if not opts then
    print("error: " .. err)
    return 2
  end
  local cases, discover_err = M.discover()
  if not cases then
    print("error: " .. discover_err)
    return 2
  end
  cases = M.filter_cases(cases, opts)
  if opts.list then
    M.list_cases(cases)
    return 0
  end
  return M.run_cases(cases)
end

return M
