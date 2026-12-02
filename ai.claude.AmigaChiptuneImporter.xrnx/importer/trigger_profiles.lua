-- Recorded per-frame profiles of triggers (pitch, volume) that the phrases bake in: a trigger whose profiles start
-- another trigger's of the same instrument and note can play that trigger's phrase, because the channel's next trigger
-- cuts the note anyway. A running arpeggio would otherwise need a phrase per note length.

local ProcessSlicer = require('importer.process_slicer')

local TriggerProfiles = {}

---True when `prefix` starts `values` (a missing array counts as empty).
---@param values integer[]|nil
---@param prefix integer[]|nil
---@return boolean
local function starts_with(values, prefix)
  values, prefix = values or {}, prefix or {}
  if #prefix > #values then
    return false
  end
  for index = 1, #prefix do
    if prefix[index] ~= values[index] then
      return false
    end
  end
  return true
end

---Lets triggers share the profiles of a longer trigger they start (in place).
---@param triggers table[] with `instrument`, `note` and the profile fields
---@param fields string[] names of the profile arrays, the first one decides the order (longest first)
function TriggerProfiles.share(triggers, fields)
  local groups = {}
  for _, trigger in ipairs(triggers) do
    local key = trigger.instrument .. ':' .. trigger.note
    groups[key] = groups[key] or {}
    table.insert(groups[key], trigger)
  end
  local first = fields[1]
  for _, group in pairs(groups) do
    table.sort(group, function(a, b)
      return #(a[first] or {}) > #(b[first] or {})
    end)
    local kept = {}
    for _, trigger in ipairs(group) do
      local shared = nil
      for _, longer in ipairs(kept) do
        local all = true
        for _, field in ipairs(fields) do
          all = all and starts_with(longer[field], trigger[field])
        end
        if all then
          shared = longer
          break
        end
      end
      if shared then
        for _, field in ipairs(fields) do
          trigger[field] = shared[field]
        end
      else
        kept[#kept + 1] = trigger
      end
    end
    ProcessSlicer.step()
  end
end

return TriggerProfiles
