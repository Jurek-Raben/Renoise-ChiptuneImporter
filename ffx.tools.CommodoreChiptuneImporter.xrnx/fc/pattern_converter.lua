-- Converts the rows of a Future Composer segment into neutral pattern data (no Renoise API), in the format of
-- `PatternConverter` (AHX) so the same pattern writer writes it.
--
-- Future Composer patterns only have notes, the sound (instrument) and the portamento flags. Everything else is in
-- the instrument and its phrases. The converter adds:
--   * the note (note + position transpose) and the instrument (sound + position sound transpose; sound n is Renoise
--     instrument n + 1, cells hold the 0-based Renoise index n),
--   * speed changes (ZL/ZK, see `Timing`) on the first row of a position,
--   * the vibrato of the sound as pattern vibrato 0Vxy (an instrument LFO would restart with every sample switch),
--     except for sounds whose phrases have the vibrato baked in (`baked_vibrato`, see `FcInstrumentWriter`),
--   * variant phrases (0Zxx) for triggers with a following pattern portamento (baked into the phrase) or with a note
--     index outside the continuous part of the period table (60.., see `FcTables.played_note`),
--   * retunes: the replayer computes the period of a running note from the position transpose of every frame, so a
--     new position with another transpose changes the pitch of a held note (billy the kid: the string on channel 3
--     plays one note over the whole song). A phrase cannot hold such a note (512 lines), so the note is triggered
--     again with a continuation phrase that plays the sound on from the reached frame (`start_frame`).

local bit = require('bit')

local PatternConverter = require('ahx.pattern_converter')
local Timing = require('ahx.timing')
local FcParser = require('fc.parser')
local FcSequence = require('fc.sequence')
local FcSimulator = require('fc.simulator')
local FcTables = require('fc.tables')

local FcPatternConverter = {}
FcPatternConverter.__index = FcPatternConverter

-- Phrases have at most 512 lines, so longer slides are not recorded.
local MAX_SLIDE_FRAMES = 512

-- Vibrato: the replayer moves a triangle between 0 and 2 · depth by `speed` per frame and adds (value - depth),
-- doubled once per 24 note indices below index 48, to the period. One cycle takes 4 · depth / speed frames. The AHX
-- vibrato (calibrated by ear, see `Resolution`) takes 64 / speed frames per cycle with x = speed · song speed / (6 ·
-- lines per row), so the FC vibrato is an AHX vibrato of speed 16 · speed / depth.
-- Renoise's vibrato is a sine; the triangle is approximated with the same rate and peak.
local AHX_SPEED_PER_FC_SPEED = 16
local VIBRATO_DIVISOR = 6
local VIBRATO_DEPTH_UNITS_PER_SEMITONE = 8
local MAX_VIBRATO = 15

---@class FcTrigger : AhxTrigger
---@field note_index integer|nil note index of a trigger that needs its own phrase (outside the continuous scale)
---@field start_frame integer|nil continuation of a running note: first simulated frame of the phrase

---@param song FcSong
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param variant_phrases table<integer, table<string, integer>> variant phrase index by instrument and variant key
---@param lines_per_row integer|nil
---@param trigger_keys table<string, string>|nil variant key by trigger id
---@param simulation_of fun(sound: integer): FcSimulation
---@param initial_speed integer
---@return table converter
function FcPatternConverter.new(
  song,
  plan,
  report,
  variant_phrases,
  lines_per_row,
  trigger_keys,
  simulation_of,
  initial_speed
)
  local self = setmetatable({}, FcPatternConverter)
  self.song = song
  self.plan = plan
  self.report = report
  self.variant_phrases = variant_phrases or {}
  self.trigger_keys = trigger_keys or {}
  self.lines_per_row = lines_per_row or 1
  self.simulation_of = simulation_of
  self.tempo = initial_speed
  ---@type FcTrigger[]
  self.triggers = {}
  -- Highest 0Vxy speed x needed at one line per row by sound (unclamped, for the automatic pattern resolution).
  self.highest_vibrato_x = {}
  -- Sounds whose phrases play the vibrato themselves (set by the caller after the instruments are written).
  self.baked_vibrato = {}
  -- Renoise instrument number by sound (set by the caller after the instruments are written; silent sounds have none).
  -- nil in the trigger pass: every sound counts as present there.
  self.instrument_of = nil
  -- The replayer toggles the portamento flag of every voice in every frame from the song start, also during the
  -- count-down of the first row (speed - 1 frames).
  local flag = (initial_speed - 1) % 2
  self.channels = {}
  for channel = 1, 4 do
    self.channels[channel] = {
      sound = nil,
      note_index = nil,
      simulation = nil,
      frames = 0,
      portamento = 0,
      pitch = 0,
      flag = flag,
      trigger = nil,
    }
  end
  return self
end

---@param cell AhxCell
---@param number string
---@param amount integer
local function add_effect(cell, number, amount)
  cell.effects[#cell.effects + 1] = { number = number, amount = amount }
end

---Peak vibrato deviation in semitones (average of up and down).
---@param depth integer
---@param index integer note index the replayer plays
---@return number
local function vibrato_semitones(depth, index)
  local period = FcTables.PERIODS[index]
  local offset = depth * 2 ^ FcTables.vibrato_shift(index)
  local up = math.log(period / math.max(1, period - offset))
  local down = math.log((period + offset) / period)
  return 12 * (up + down) / 2 / math.log(2)
end

---0-based Renoise instrument of a sound; nil for a silent sound (no instrument).
---@param sound integer
---@return integer|nil
function FcPatternConverter:instrument_value(sound)
  if not self.instrument_of then
    return sound
  end
  local number = self.instrument_of[sound]
  return number and number - 1
end

---Selects the variant phrase of a trigger (0Zxx) when the trigger pass gave it one.
---@param cell AhxCell
---@param channel integer
---@param sound integer
function FcPatternConverter:add_variant(cell, channel, sound)
  local key = self.trigger_keys[self.row_id .. ':' .. channel]
  if key then
    local variants = self.variant_phrases[sound + 1]
    local index = variants and variants[key]
    if index then
      add_effect(cell, '0Z', index)
    else
      self.report('variant phrase beyond the phrase limit (played without slide / from the start)')
    end
  end
end

---First simulated frame of a continuation `frames` frames after the note-on (inside the loop when beyond it).
---@param simulation FcSimulation
---@param frames integer
---@return integer|nil nil when the sound has ended silently (nothing to continue)
local function continuation_frame(simulation, frames)
  local frame = frames + 1
  local count = #simulation.frames
  local loop_start, loop_end = simulation.loop_start, simulation.loop_end
  if frame > count then
    if not loop_start then
      frame = count
    else
      frame = loop_start + (frame - loop_start) % (loop_end - loop_start + 1)
    end
  end
  if loop_start and frame >= loop_start then
    local audible = false
    for index = loop_start, loop_end do
      audible = audible or simulation.frames[index].volume > 0
    end
    if not audible then
      return nil
    end
  end
  return frame
end

---Converts the step of one channel.
---@param channel integer 1..4
---@param step FcStep
---@return AhxCell
function FcPatternConverter:convert_step(channel, step)
  local state = self.channels[channel]
  local cell = { effects = {} }

  if step.note ~= 0 then
    local note_index = FcSequence.note_index(step)
    local sound = bit.band(step.info, 0x3f) + step.sound_transpose
    state.pitch = 0
    state.portamento = 0
    state.trigger = nil
    local instrument = sound >= 0 and sound < self.song.instrument_count and self:instrument_value(sound)
    if not instrument then
      -- Out of range: the replayer plays its silent default sequence. A silent sound has no instrument either.
      cell.note_off = true
      state.sound = nil
      state.simulation = nil
      if sound < 0 or sound >= self.song.instrument_count then
        self.report('sound number out of range (silent note)')
      end
    else
      cell.note = FcTables.renoise_note(note_index)
      cell.instrument = instrument
      state.sound = sound
      state.raw_note = bit.band(step.note, 0x7f)
      state.note_index = note_index
      state.simulation = self.simulation_of(sound)
      state.frames = 0
      state.triggering = true
      self:add_variant(cell, channel, sound)
    end
  elseif state.simulation then
    -- Retune: the position transpose changes the pitch of the running note.
    local note_index = bit.band(state.raw_note + step.transpose, 0x7f)
    if note_index ~= state.note_index then
      state.note_index = note_index
      local start_frame = continuation_frame(state.simulation, state.frames)
      local instrument = self:instrument_value(state.sound)
      if start_frame and instrument then
        cell.note = FcTables.renoise_note(note_index)
        cell.instrument = instrument
        state.triggering = true
        state.start_frame = start_frame
        self:add_variant(cell, channel, state.sound)
      end
    end
  end

  if bit.band(step.info, 0x40) ~= 0 then
    state.portamento = 0
  elseif bit.band(step.info, 0x80) ~= 0 then
    state.portamento = step.portamento
    if self.song.version == FcParser.VERSION_10 then
      state.portamento = state.portamento * 2
    end
  end

  self:add_vibrato(cell, state)
  return cell
end

---Runs the pattern portamento of a channel through the frames of the row and records the slide period of every frame
---for the channel's current trigger.
---@param channel integer
---@param cell AhxCell
function FcPatternConverter:advance_portamento(channel, cell)
  local state = self.channels[channel]
  if state.triggering then
    state.triggering = false
    local note_index = state.note_index
    local canonical = FcTables.canonical_index(cell.note)
    local own_index = not FcTables.same_periods(
      note_index,
      canonical,
      state.simulation.transposes,
      state.simulation.with_vibrato and state.simulation.with_vibrato.has_vibrato
    )
    -- The slides of a continuation start from the portamento pitch the note has reached.
    state.trigger = {
      id = self.row_id .. ':' .. channel,
      instrument = state.sound + 1,
      note = cell.note,
      note_index = (own_index or state.start_frame) and note_index or nil,
      start_frame = state.start_frame,
      slides = {},
    }
    state.start_frame = nil
    self.triggers[#self.triggers + 1] = state.trigger
  end
  for _ = 1, self.tempo do
    state.flag = 1 - state.flag
    if state.flag == 1 and state.portamento ~= 0 then
      if state.portamento > 0x1f then
        state.pitch = state.pitch + bit.band(state.portamento, 0x1f)
      else
        state.pitch = state.pitch - state.portamento
      end
    end
    local trigger = state.trigger
    if trigger and #trigger.slides < MAX_SLIDE_FRAMES then
      trigger.slides[#trigger.slides + 1] = state.pitch
    end
  end
end

---Writes 0Vxy on rows where the vibrato of the playing sound runs (after its delay, until the next trigger).
---@param cell AhxCell
---@param state table channel state
function FcPatternConverter:add_vibrato(cell, state)
  local simulation = state.simulation
  if simulation and not self.baked_vibrato[state.sound] then
    local frame = FcSimulator.frame_at(simulation, state.frames + 1)
    local frames_per_line = self.tempo / self.lines_per_row
    local first_sub = nil
    for sub = 0, self.lines_per_row - 1 do
      if state.frames + (sub + 0.5) * frames_per_line > simulation.vibrato_delay then
        first_sub = sub
        break
      end
    end
    if first_sub and frame.vibrato_speed > 0 and frame.vibrato_depth > 0 then
      local ahx_speed = AHX_SPEED_PER_FC_SPEED * frame.vibrato_speed / frame.vibrato_depth
      local x_at_one = ahx_speed * self.tempo / VIBRATO_DIVISOR
      self.highest_vibrato_x[state.sound] = math.max(self.highest_vibrato_x[state.sound] or 0, x_at_one)
      local speed = math.floor(x_at_one / self.lines_per_row + 0.5)
      local index = FcTables.frame_index(state.note_index, frame.transpose)
      local depth =
        math.floor(vibrato_semitones(frame.vibrato_depth, index) * VIBRATO_DEPTH_UNITS_PER_SEMITONE + 0.5)
      if speed > MAX_VIBRATO or depth > MAX_VIBRATO then
        self.report('vibrato speed/depth above F (clamped)')
      end
      if depth > 0 then
        cell.vibrato = {
          amount = math.min(MAX_VIBRATO, math.max(1, speed)) * 16 + math.min(MAX_VIBRATO, depth),
          first_sub = first_sub,
        }
      end
    end
  end
  state.frames = state.frames + self.tempo
end

---Converts one segment into pattern data.
---@param segment FcSegment
---@param segment_index integer
---@return AhxPatternData
function FcPatternConverter:convert(segment, segment_index)
  local data = {
    segment = segment,
    number_of_lines = (segment.last_row + 1) * self.lines_per_row,
    channels = { {}, {}, {}, {} },
    effect_columns = 0,
    uses_delay = false,
  }
  local key_parts = { data.number_of_lines }

  for row = 0, segment.last_row do
    local line = row * self.lines_per_row + 1
    self.row_id = segment_index .. ':' .. row
    -- The first pattern always sets the speed: the song loops back to it (the replayer reads the speed of the first
    -- position again), and Renoise keeps the last ZL/ZK when playback starts again from the top.
    local tempo_changed = row == 0 and segment.speed and (segment.speed ~= self.tempo or segment_index == 1)
    if tempo_changed then
      -- The speed of a position applies from its first row on (the replayer reads it before the row's frames).
      self.tempo = segment.speed
    end
    local cells = {}
    for channel = 1, 4 do
      cells[channel] = self:convert_step(channel, segment.rows[row][channel])
      self:advance_portamento(channel, cells[channel])
    end
    if tempo_changed then
      local lpb, tpl, exact = Timing.for_speed(self.plan, self.tempo, self.lines_per_row)
      if not exact then
        self.report(('speed %d (approximated)'):format(self.tempo))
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

---All triggers of a sequence with the slide that follows each of them (pre-pass before the instruments are written),
---and the highest vibrato speed x at one line per row by sound.
---@param song FcSong
---@param plan AhxTimingPlan
---@param sequence FcSequence
---@param simulation_of fun(sound: integer): FcSimulation
---@return FcTrigger[] triggers
---@return table<integer, number> highest_vibrato_x by sound
function FcPatternConverter.scan_triggers(song, plan, sequence, simulation_of)
  local converter =
    FcPatternConverter.new(song, plan, function() end, {}, 1, nil, simulation_of, sequence.initial_speed)
  for index, segment in ipairs(sequence.segments) do
    converter:convert(segment, index)
  end
  return converter.triggers, converter.highest_vibrato_x
end

return FcPatternConverter
