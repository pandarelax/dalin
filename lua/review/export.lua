-- Versioned feedback export envelope shared by editor and CLI.

local api = require("review.api")
local contracts = require("review.contracts")
local json = require("review.export.json")
local markdown = require("review.export.markdown")
local store = require("review.store")

local M = {}

M.SCHEMA = "efiew.feedback/1"

local function with_empty_object(value)
  if type(value) ~= "table" then
    return value
  end
  if next(value) ~= nil then
    return value
  end
  return vim.empty_dict()
end

function M.build(request)
  request = request or {}
  local root = store.resolve_root(request)
  if not root.ok then
    return root
  end
  local loaded = store.read_session({
    storage_root = root.value,
    session_id = request.session or request.session_id,
  })
  if not loaded.ok then
    return loaded
  end
  local document = loaded.value

  local filters = {
    resolution = request.resolution or (request.include_resolved and "all") or "open",
    disposition = request.disposition,
    anchor_state = request.anchor_state,
    path = request.path,
    type = request.type,
    scope = request.scope,
    include_deleted = request.include_deleted == true,
  }
  local entries_result = api.entries({
    session = document.id,
    storage_root = root.value,
    resolution = filters.resolution,
    disposition = filters.disposition,
    anchor_state = filters.anchor_state,
    path = filters.path,
    type = filters.type,
    scope = filters.scope,
    include_deleted = filters.include_deleted,
  })
  if not entries_result.ok then
    return entries_result
  end
  local threads = entries_result.value.entries
  if request.ids ~= nil then
    local wanted = {}
    for _, id in ipairs(request.ids) do
      wanted[id] = true
    end
    local filtered = {}
    for _, entry in ipairs(threads) do
      if wanted[entry.id] then
        filtered[#filtered + 1] = entry
      end
    end
    threads = filtered
  end

  local reviewed = {}
  local seen_paths = {}
  for _, entry in ipairs(threads) do
    if entry.path and not seen_paths[entry.path] then
      seen_paths[entry.path] = true
      local result = api.reviewed({
        session = document.id,
        storage_root = root.value,
        path = entry.path,
      })
      if result.ok then
        reviewed[entry.path] = result.value
      end
    end
  end

  local revision = nil
  for _, candidate in ipairs(document.revisions) do
    if candidate.id == document.current_revision_id then
      revision = candidate
      break
    end
  end

  return contracts.ok({
    schema = M.SCHEMA,
    session = {
      id = document.id,
      name = document.name,
      generation = document.generation,
      current_revision_id = document.current_revision_id,
      source = document.source,
      comparison = document.comparison,
    },
    revision = revision,
    filters = filters,
    feedback_generation = document.generation,
    threads = threads,
    reviewed = with_empty_object(reviewed),
    count = #threads,
  })
end

local function format_from_path(path)
  if type(path) == "string" and path:match("%.json$") then
    return "json"
  elseif type(path) == "string" and path:match("%.md$") then
    return "markdown"
  end
  return nil
end

function M.run(request)
  request = request or {}
  local built = M.build(request)
  if not built.ok then
    return built
  end
  local envelope = built.value
  local json_text = json.encode(envelope)
  local markdown_text = markdown.render(envelope)
  local written = nil

  if request.out ~= nil then
    local format = request.format or format_from_path(request.out)
    if format == "json" then
      local result = json.write(request.out, envelope)
      if not result.ok then
        return result
      end
      written = result.value
    elseif format == "markdown" then
      local result = markdown.write(request.out, envelope)
      if not result.ok then
        return result
      end
      written = result.value
    else
      return contracts.err("invalid_request", "explicit --out requires json or markdown format", {
        out = request.out,
      })
    end
  end

  return contracts.ok({
    envelope = envelope,
    json = json_text,
    markdown = markdown_text,
    out = written,
  })
end

return M
