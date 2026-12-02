-- Constant tables of the Future Composer replayer and the mapping of its notes to Renoise notes. Indices are 0-based
-- like in the original.

local bit = require('bit')

local FcTables = {}

FcTables.MIN_PERIOD = 113
FcTables.MAX_PERIOD = 3424

-- Note numbers index the period table modulo 128 (the replayer masks them).
FcTables.NOTE_MASK = 0x7f

-- Note periods of Future Composer: five octaves from 1712, then the highest held, then one octave below 1712, then
-- the first three octaves again, then the highest held.
local period_table = {
  1712, 1616, 1524, 1440, 1356, 1280, 1208, 1140, 1076, 1016, 960, 906, 856, 808, 762, 720, 678, 640, 604, 570, 538,
  508, 480, 453, 428, 404, 381, 360, 339, 320, 302, 285, 269, 254, 240, 226, 214, 202, 190, 180, 170, 160, 151, 143,
  135, 127, 120, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 3424, 3232, 3048, 2880, 2712, 2560,
  2416, 2280, 2152, 2032, 1920, 1812, 1712, 1616, 1524, 1440, 1356, 1280, 1208, 1140, 1076, 1016, 960, 906, 856, 808,
  762, 720, 678, 640, 604, 570, 538, 508, 480, 453, 428, 404, 381, 360, 339, 320, 302, 285, 269, 254, 240, 226, 214,
  202, 190, 180, 170, 160, 151, 143, 135, 127, 120, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113,
}

-- Period per note index, 0-based: PERIODS[0..127].
FcTables.PERIODS = {}
for index = 1, #period_table do
  FcTables.PERIODS[index - 1] = period_table[index]
end

-- Period 1712 (note index 0) is Renoise C-2: period 856 is Renoise C-3 like AHX C-3 (see `SampleWriter`).
local NOTE_ZERO = 24
local REFERENCE_PERIOD = 856
local REFERENCE_NOTE = 36

---@param value number
---@return number
local function log2(value)
  return math.log(value) / math.log(2)
end

---The note of the continuous scale (semitones above note index 0) that a note index plays: the period table is not
---continuous (48..59 and 108..127 repeat the highest period, 60..71 are the octave below note 0, 72..107 repeat
---0..35). Songs use 60.. for deep bass notes (Billy the Kid plays its bass on note 73 = period 1616 = note 1).
---@param index integer note index (masked to 0..127)
---@return integer -12..47
function FcTables.played_note(index)
  return math.floor(12 * log2(FcTables.PERIODS[0] / FcTables.PERIODS[bit.band(index, FcTables.NOTE_MASK)]) + 0.5)
end

---Renoise note of a note index (C-1..B-5, 12..71: the same keys as the AHX notes).
---@param index integer
---@return integer
function FcTables.renoise_note(index)
  return NOTE_ZERO + FcTables.played_note(index)
end

---The note index the plain phrase of a Renoise note is built with (inside the continuous part of the table).
---@param note integer Renoise note 12..71
---@return integer
function FcTables.canonical_index(note)
  local played = note - NOTE_ZERO
  if played < 0 then
    -- The octave below note index 0 (60..71).
    return played + 72
  end
  return math.min(played, 47)
end

---True when two note indices play the same periods with all the given frequency sequence transposes (so the phrase
---of one serves the other).
---@param first integer
---@param second integer
---@param transposes integer[] non-negative transposes (negative ones are fixed notes, independent of the note)
---@param vibrato boolean|nil the vibrato depth must match too (it doubles per octave below index 48)
---@return boolean
function FcTables.same_periods(first, second, transposes, vibrato)
  local periods, mask = FcTables.PERIODS, FcTables.NOTE_MASK
  local function same(offset)
    local a, b = bit.band(first + offset, mask), bit.band(second + offset, mask)
    return periods[a] == periods[b] and (not vibrato or FcTables.vibrato_shift(a) == FcTables.vibrato_shift(b))
  end
  if not same(0) then
    return false
  end
  for _, transpose in ipairs(transposes) do
    if not same(transpose) then
      return false
    end
  end
  return true
end

---Note index the replayer plays for a frequency sequence transpose: a negative transpose is a fixed note.
---@param note_index integer note + position transpose (0..127)
---@param transpose integer signed frequency sequence value
---@return integer 0..127
function FcTables.frame_index(note_index, transpose)
  if transpose >= 0 then
    return bit.band(transpose + note_index, FcTables.NOTE_MASK)
  end
  return bit.band(transpose, FcTables.NOTE_MASK)
end

---Exact Renoise pitch (fractional note) of a period.
---@param index integer note index the period belongs to
---@param period number
---@param tempered boolean the note sits exactly on its Renoise note, a period offset is relative to that
---@return number
function FcTables.pitch_of(index, period, tempered)
  if tempered then
    return FcTables.renoise_note(index) + 12 * log2(FcTables.PERIODS[bit.band(index, FcTables.NOTE_MASK)] / period)
  end
  return REFERENCE_NOTE + 12 * log2(REFERENCE_PERIOD / period)
end

---Number of times the replayer doubles the vibrato offset for a note index (low notes have large periods).
---@param index integer
---@return integer
function FcTables.vibrato_shift(index)
  local shift = 0
  local base = index * 2 + 160
  while base < 256 do
    shift = shift + 1
    base = base + 24
  end
  return shift
end

return FcTables
