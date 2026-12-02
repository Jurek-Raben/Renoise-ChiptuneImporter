-- Converts the recorded rows of a Delta Music 2 segment (`Dm2Scan`) into neutral pattern data (no Renoise API), in the
-- format of `PatternConverter` (AHX) so the same pattern writer writes it.
--
-- The converter adds:
--   * the note (row note + track transpose) and the instrument (instrument n is played by the Renoise instrument that
--     `instrument_of` gives; silent instruments have none, their notes become note-offs),
--   * the variant phrase (0Zxx) of a trigger whose pitch the pattern changes (arpeggio, portamento, pitch bend,
--     transposes of a held note): its period offsets are baked into the phrase,
--   * speed changes (ZL/ZK, see `Timing`; a row lasts speed + 1 frames),
--   * the master volume (effect 6) as channel volume 0Mxx. The volume limit (effect 5) is baked into the phrases (the
--     replayer plays min(envelope, limit); as channel volume it scaled the envelope instead, so echoes with a low limit
--     were far too quiet and faded too early: martin galway - arkanoid, position 89),
--   * The LED filter (effect 1) is reported, not converted.

local Timing = require('ahx.timing')
local PatternConverter = require('ahx.pattern_converter')
local Dm2Replayer = require('dm2.replayer')

local Dm2PatternConverter = {}
Dm2PatternConverter.__index = Dm2PatternConverter

---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param variant_phrases table<integer, table<string, integer>> variant phrase index by instrument + 1 and variant key
---@param trigger_keys table<string, string> variant key by trigger id
---@param instrument_of table<integer, integer> Renoise instrument number by 0-based DM2 instrument
---@param initial_speed integer frames of the first row
---@return table converter
function Dm2PatternConverter.new(plan, report, variant_phrases, trigger_keys, instrument_of, initial_speed)
  local self = setmetatable({}, Dm2PatternConverter)
  self.plan = plan
  self.report = report
  self.variant_phrases = variant_phrases
  self.trigger_keys = trigger_keys
  self.instrument_of = instrument_of
  -- Fields `PatternConverter.place` reads.
  self.lines_per_row = 1
  self.tempo = initial_speed
  self.channel_volumes = {}
  return self
end

---@param cell AhxCell
---@param number string
---@param amount integer
local function add_effect(cell, number, amount)
  cell.effects[#cell.effects + 1] = { number = number, amount = amount }
end

---@param data Dm2Cell
---@param channel integer
---@param row Dm2RowData
---@return AhxCell
function Dm2PatternConverter:convert_cell(data, channel, row)
  local cell = { effects = {} }
  local trigger = data.trigger
  if trigger then
    local number = self.instrument_of[data.sample]
    if trigger.note and number then
      cell.note = trigger.note
      cell.instrument = number - 1
      local key = self.trigger_keys[trigger.id]
      if key then
        local variants = self.variant_phrases[trigger.instrument]
        local index = variants and variants[key]
        if index then
          add_effect(cell, '0Z', index)
        else
          self.report('variant phrase beyond the phrase limit (played without pattern pitch changes)')
        end
      end
    else
      -- A silent instrument or a note without period: the replayer plays nothing.
      cell.note_off = true
    end
  end
  if data.effect == Dm2Replayer.EFFECT_FILTER then
    self.report('LED filter (effect 1)')
  end

  -- Channel volume: master volume (0Mxx: xx / 0xFF).
  local amount = math.floor(row.master_volume * 0xff + 0.5)
  if amount ~= self.channel_volumes[channel] then
    add_effect(cell, '0M', amount)
    self.channel_volumes[channel] = amount
  end
  return cell
end

---Converts one segment into pattern data.
---@param segment Dm2Segment
---@param segment_index integer
---@return AhxPatternData
function Dm2PatternConverter:convert(segment, segment_index)
  local data = {
    segment = segment,
    number_of_lines = (segment.last_row + 1) * self.lines_per_row,
    channels = { {}, {}, {}, {} },
    effect_columns = 0,
    uses_delay = false,
  }
  local key_parts = { data.number_of_lines }
  for row_index = 0, segment.last_row do
    local row = segment.rows[row_index]
    local line = row_index * self.lines_per_row + 1
    local cells = {}
    for channel = 1, 4 do
      cells[channel] = self:convert_cell(row.cells[channel], channel, row)
    end
    -- The first pattern always sets the speed (the song loops back to it, and Renoise keeps the last ZL/ZK).
    if row.tempo ~= self.tempo or (segment_index == 1 and row_index == 0) then
      self.tempo = row.tempo
      local lpb, tpl, exact = Timing.for_speed(self.plan, self.tempo, self.lines_per_row)
      if not exact then
        -- Delta Music 2's speed is the row length minus 1 (SoundMon sets `speed_offset` to 0).
        self.report(('speed %d (approximated)'):format(self.tempo - (self.speed_offset or 1)))
      end
      add_effect(cells[1], 'ZL', lpb)
      add_effect(cells[1], 'ZK', tpl)
    end
    for channel = 1, 4 do
      PatternConverter.place(self, data.channels[channel], line, cells[channel])
    end
  end

  for channel = 1, 4 do
    for line = 1, data.number_of_lines do
      local cell = data.channels[channel][line]
      if cell then
        data.effect_columns = math.max(data.effect_columns, #cell.effects)
        data.uses_delay = data.uses_delay or cell.delay ~= nil
        key_parts[#key_parts + 1] = ('%d:%d=%s'):format(line, channel, PatternConverter.cell_key(cell))
      end
    end
  end
  data.key = table.concat(key_parts, ';')
  return data
end

return Dm2PatternConverter
