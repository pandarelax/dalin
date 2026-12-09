-- Ticket/phase test runner. `tests/run.lua` is the executable wrapper; this
-- module is requireable so self-tests can exercise selection and failure paths
-- without another process.

local H = require("tests.harness")

local M = {}

local function plugin_root()
  return H.plugin_root
end

local function usage()
  return table.concat({
    "usage: nvim --clean --headless -l tests/run.lua <selector>",
    "selectors:",
    "  --ticket <ID>   run cases tagged with the ticket ID (for example EFW-001)",
    "  --phase <ID>    run cases tagged with the phase ID (for example M0)",
    "  --all           run every discovered case",
    "  --list          list discovered cases and exit",
  }, "\n")
end

function M.parse_args(argv)
  local opts = { ticket = nil, phase = nil, all = false, list = false }

  local index = 1
  while index <= #argv do
    local arg = argv[index]
    if arg == "--ticket" or arg == "--phase" then
      local key = arg:sub(3)
      local value = argv[index + 1]
      if value == nil or value == "" then
        return nil, arg .. " requires a value"
      end
      if opts[key] ~= nil then
        return nil, arg .. " was provided more than once"
      end
      opts[key] = value
      index = index + 2
    elseif arg == "--all" then
      opts.all = true
      index = index + 1
    elseif arg == "--list" then
      opts.list = true
      index = index + 1
    else
      return nil, ("unknown argument: %s\n%s"):format(arg, usage())
    end
  end

  return opts
end

local function validate_case(case, source)
  if type(case) ~= "table" then
    return nil, source .. ": case must be a table"
  end
  if type(case.name) ~= "string" or case.name == "" then
    return nil, source .. ": case.name must be a non-empty string"
  end
  if type(case.run) ~= "function" then
    return nil, source .. ": case.run must be a function"
  end
  if type(case.tags) ~= "table" or #case.tags == 0 then
    return nil, source .. ": case.tags must be a non-empty list"
  end
  for _, tag in ipairs(case.tags) do
    if type(tag) ~= "string" or tag == "" then
      return nil, source .. ": every case tag must be a non-empty string"
    end
  end
  case.source = source
  return case
end

function M.discover()
  local cases_dir = plugin_root() .. "/tests/cases"
  if vim.fn.isdirectory(cases_dir) ~= 1 then
    return nil, "missing test directory: " .. cases_dir
  end

  local names = vim.fn.readdir(cases_dir)
  table.sort(names)

  local cases = {}
  for _, name in ipairs(names) do
    if name:match("%.lua$") then
      local path = cases_dir .. "/" .. name
      local ok, loaded = pcall(dofile, path)
      if not ok then
        return nil, ("failed to load %s: %s"):format(path, tostring(loaded))
      end
      if type(loaded) ~= "table" then
        return nil, path .. ": test file must return a list of cases"
      end
      for _, case in ipairs(loaded) do
        local valid, err = validate_case(case, path)
        if not valid then
          return nil, err
        end
        cases[#cases + 1] = valid
      end
    end
  end

  return cases
end

local function tag_matches(case, tag)
  for _, candidate in ipairs(case.tags) do
    if candidate == tag then
      return true
    end
  end
  return false
end

function M.filter_cases(cases, opts)
  local selectors = {}
  if opts.ticket then
    selectors[#selectors + 1] = opts.ticket
  end
  if opts.phase then
    selectors[#selectors + 1] = opts.phase
  end

  if #selectors == 0 and not opts.all then
    return nil, "no selector provided; use --ticket, --phase, or --all"
  end

  local selected = {}
  for _, case in ipairs(cases) do
    local matches = true
    for _, selector in ipairs(selectors) do
      if not tag_matches(case, selector) then
        matches = false
        break
      end
    end
    if matches then
      selected[#selected + 1] = case
    end
  end

  if #selected == 0 then
    return nil, ("no cases matched %s"):format(table.concat(selectors, " + "))
  end

  return selected
end

local function label(case)
  return ("%s [%s] (%s)"):format(
    case.name,
    table.concat(case.tags, ","),
    case.source or "direct"
  )
end

function M.run_cases(cases)
  if #cases == 0 then
    return 2
  end

  local passed = 0
  local failed = 0

  for _, case in ipairs(cases) do
    local ctx = H.context(case)
    local ok, err = xpcall(function()
      case.run(ctx)
    end, debug.traceback)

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

  if opts.list then
    M.list_cases(cases)
    return 0
  end

  local selected, filter_err = M.filter_cases(cases, opts)
  if not selected then
    print("error: " .. filter_err)
    return 2
  end

  return M.run_cases(selected)
end

return M
