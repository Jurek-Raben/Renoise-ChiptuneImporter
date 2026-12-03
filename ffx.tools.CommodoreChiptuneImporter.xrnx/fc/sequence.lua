-- Plays the rows of a Future Composer song (the pattern part of the replayer's `processFrame`) and splits them into
-- segments: a segment starts on the row where the channels read the next position line and becomes one Renoise
-- pattern.
--
-- Every channel reads the next pattern and transposes of the shared position list when its pattern ends (32 rows or
-- the end mark 0x49). Normally all four do that on the same row; when one ends early, the replayer reads the
-- position list out of step, and so does this (the segment then starts on that row).

local bit = require('bit')

local FcParser = require('fc.parser')

local FcSequence = {}

-- Renoise allows at most 1000 sequence slots.
local MAX_SEGMENTS = 1000
local PATTERN_STEPS = 64
local PATTERN_END = 0x49
local DEFAULT_SPEED = 3
local CHANNEL_COUNT = 4

---@class FcStep
---@field note integer note byte (0 = no note; the note is `note & 0x7f`)
---@field info integer sound (bits 0..5) and portamento flags (0x40 off, 0x80 on)
---@field portamento integer portamento value of a step with 0x80 (the info byte of the next step)
---@field transpose integer position transpose of the channel
---@field sound_transpose integer position sound transpose of the channel

---@class FcSegment
---@field position integer 0-based position line the segment starts with
---@field first_row integer always 0
---@field last_row integer 0-based, inclusive
---@field speed integer|nil speed read on the first row (nil = unchanged)
---@field rows table<integer, FcStep[]> rows[row 0..last_row][channel 1..4]

---@class FcSequence
---@field segments FcSegment[]
---@field loop_to integer|nil 1-based segment index the song loops back to
---@field truncated boolean the segment limit was reached
---@field initial_speed integer
---@field desynchronized boolean some channel read the position list on its own

---@param song FcSong
---@return FcSequence
function FcSequence.build(song)
  local Reader = FcParser.Reader
  local sequence = Reader.new(song.sequence, song.sequence_length)
  local patterns = Reader.new(song.patterns, song.patterns_length)
  local end_position = song.position_count * FcParser.SEQUENCE_LINE_SIZE
  local result = { segments = {}, loop_to = nil, truncated = false, desynchronized = false }
  if song.position_count == 0 then
    result.initial_speed = DEFAULT_SPEED
    return result
  end

  local voices = {}
  for channel = 1, CHANNEL_COUNT do
    -- Read one after the other (the evaluation order inside a table constructor is not defined).
    local pattern = sequence:u8() * 64
    local transpose = sequence:s8()
    local sound_transpose = sequence:s8()
    voices[channel] = { pattern = pattern, transpose = transpose, sound_transpose = sound_transpose, step = 0 }
  end
  local speed = sequence:u8()
  if speed == 0 then
    speed = DEFAULT_SPEED
  end
  result.initial_speed = speed

  local segment = nil
  while true do
    local base = sequence.pos
    local completed = false
    local readers = 0
    local steps = {}
    for channel = 1, CHANNEL_COUNT do
      local voice = voices[channel]
      local value = patterns:at(voice.pattern + voice.step)
      if voice.step >= PATTERN_STEPS or value == PATTERN_END then
        if sequence.pos == end_position then
          sequence:set(0)
          completed = true
        end
        readers = readers + 1
        voice.step = 0
        voice.pattern = sequence:u8() * 64
        voice.transpose = sequence:s8()
        voice.sound_transpose = sequence:s8()
        value = patterns:at(voice.pattern)
      end
      local info = patterns:at(voice.pattern + voice.step + 1)
      steps[channel] = {
        note = value,
        info = info,
        -- The replayer reads the value one byte behind the next step's note, i.e. the next step's info byte.
        portamento = patterns:at(voice.pattern + voice.step + 3),
        transpose = voice.transpose,
        sound_transpose = voice.sound_transpose,
      }
      voice.step = voice.step + 2
    end
    if completed then
      -- The song starts over from its first position.
      result.loop_to = 1
      break
    end

    local row_speed = nil
    if sequence.pos ~= base then
      if readers ~= CHANNEL_COUNT then
        result.desynchronized = true
      end
      local value = sequence:u8()
      if value ~= 0 then
        row_speed = value
      end
    end
    if not segment or sequence.pos ~= base then
      if #result.segments >= MAX_SEGMENTS then
        result.truncated = true
        break
      end
      segment = {
        position = segment and math.floor((sequence.pos - 1) / FcParser.SEQUENCE_LINE_SIZE) or 0,
        first_row = 0,
        last_row = -1,
        -- The first position carries the initial speed: the replayer reads it again when the song starts over.
        speed = segment and row_speed or speed,
        rows = {},
      }
      result.segments[#result.segments + 1] = segment
    end
    segment.last_row = segment.last_row + 1
    segment.rows[segment.last_row] = steps
  end

  return result
end

---All speeds the song uses (the initial one and every non-zero speed of a position line).
---@param song FcSong
---@return integer[]
function FcSequence.speeds(song)
  local seen, speeds = {}, {}
  local function add(speed)
    if speed > 0 and not seen[speed] then
      seen[speed] = true
      speeds[#speeds + 1] = speed
    end
  end
  local initial = song.position_count > 0 and song.sequence[12] or 0
  add(initial ~= 0 and initial or DEFAULT_SPEED)
  for position = 0, song.position_count - 1 do
    add(song.sequence[position * FcParser.SEQUENCE_LINE_SIZE + 12] or 0)
  end
  return speeds
end

---The note index a step plays (note + position transpose, masked like the replayer).
---@param step FcStep
---@return integer
function FcSequence.note_index(step)
  return bit.band(bit.band(step.note, 0x7f) + step.transpose, 0x7f)
end

return FcSequence
