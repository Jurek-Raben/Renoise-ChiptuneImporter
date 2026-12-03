-- SidMon 1 song loader and replayer without sound output: it keeps the state the conversion reads frame by frame.
--
-- Port of the SidMon player of Flod JS 2.1 (Christian Corti, Neoart) in the version of the WaveTableImporter project
-- (src/shared/sidMon/sidMonReplayer.ts), step by step. Its differences to Flod are kept: an instrument whose sample
-- header lies outside the file stays as a silent one, reads outside the tables give empty rows and periods of 0, and
-- every player mixes the waves and changes the instruments in copies. Tables are 0-based like the original.

local bit = require('bit')

local FcParser = require('fc.parser')

local Sd1Replayer = {}

local CHANNEL_COUNT = 4
local VERSION_0FFA = 0x0ffa
local VERSION_1170 = 0x1170
local VERSION_11C6 = 0x11c6
local VERSION_1444 = 0x1444
-- The code the loader looks for: `lea x(pc),a0; adda.l -44(a0),a0` (Flod's loader).
local CODE_LEA = 0x41fa
local CODE_ADD = 0xd1e8
local CODE_DISPLACEMENT = 0xffd4
local CODE_0FFA_DISPLACEMENT = 0x0fec
local CODE_1444_DISPLACEMENT = 0x1466
local STEP_SIZE = 6
local ROW_SIZE = 5
local WAVE_LENGTH = 32
local WAVE_LIST_END = 0xff
local WAVE_LIST_SIZE = 16
local ARPEGGIO_SIZE = 16
local INSTRUMENT_LIMIT = 63
local FIRST_SAMPLE_WAVEFORM = 16
local FINETUNE_STEP = 67
local FINETUNE_LIMIT = 15
local NOTE_HOLD = 0xff
local NOTE_1444_OFFSET = 469
local SAMPLE_1444_FIRST = 60
local LOOP_SHORTEST = 6
local REPEAT_0FFA = 2
local REPEAT_DEFAULT = 4
local DEFAULT_SPEED = 4
local TRANSPOSE_LIMIT = 99
local EMBEDDED_SAMPLE_LENGTHS = { 1166, 408, 908 }
local EMBEDDED_SAMPLE_VOLUME = 64
local EMBEDDED_SAMPLE_REPEAT = 4
local EMBEDDED_POINTER_POSITIONS = { 0x71c, 0x6fc }
local EMBEDDED_POINTER_CODE = 0x4dfa
local ENVELOPE_ATTACK = 0
local ENVELOPE_DECAY = 2
local ENVELOPE_SUSTAIN = 4
local ENVELOPE_RELEASE = 6
local ENVELOPE_END = 8
local LOWEST_COUNTER = -256
local EFFECT_ATTACK = 0
local EFFECT_SPEED = 2
local EFFECT_PATTERN_LENGTH = 3
local PERIOD_MAXIMUM = 65535
local VOLUME_MAXIMUM = 64

Sd1Replayer.CHANNEL_COUNT = CHANNEL_COUNT
Sd1Replayer.FIRST_SAMPLE_WAVEFORM = FIRST_SAMPLE_WAVEFORM
Sd1Replayer.WAVE_LENGTH = WAVE_LENGTH
Sd1Replayer.EFFECT_SPEED = EFFECT_SPEED
Sd1Replayer.NOTE_HOLD = NOTE_HOLD

local period_table = {
  0, 5760, 5424, 5120, 4832, 4560, 4304, 4064, 3840, 3616, 3424, 3232, 3048, 2880, 2712, 2560, 2416, 2280, 2152, 2032,
  1920, 1808, 1712, 1616, 1524, 1440, 1356, 1280, 1208, 1140, 1076, 1016, 960, 904, 856, 808, 762, 720, 678, 640, 604,
  570, 538, 508, 480, 452, 428, 404, 381, 360, 339, 320, 302, 285, 269, 254, 240, 226, 214, 202, 190, 180, 170, 160,
  151, 143, 135, 127, 0, 0, 0, 0, 0, 0, 0, 4028, 3806, 3584, 3394, 3204, 3013, 2855, 2696, 2538, 2395, 2268, 2141,
  2014, 1903, 1792, 1697, 1602, 1507, 1428, 1348, 1269, 1198, 1134, 1071, 1007, 952, 896, 849, 801, 754, 714, 674,
  635, 599, 567, 536, 504, 476, 448, 425, 401, 377, 357, 337, 310, 300, 284, 268, 252, 238, 224, 213, 201, 189, 179,
  169, 159, 150, 142, 134, 0, 0, 0, 0, 0, 0, 0, 3993, 3773, 3552, 3364, 3175, 2987, 2830, 2672, 2515, 2374, 2248,
  2122, 1997, 1887, 1776, 1682, 1588, 1494, 1415, 1336, 1258, 1187, 1124, 1061, 999, 944, 888, 841, 794, 747, 708,
  668, 629, 594, 562, 531, 500, 472, 444, 421, 397, 374, 354, 334, 315, 297, 281, 266, 250, 236, 222, 211, 199, 187,
  177, 167, 158, 149, 141, 133, 0, 0, 0, 0, 0, 0, 0, 3957, 3739, 3521, 3334, 3147, 2960, 2804, 2648, 2493, 2353, 2228,
  2103, 1979, 1870, 1761, 1667, 1574, 1480, 1402, 1324, 1247, 1177, 1114, 1052, 990, 935, 881, 834, 787, 740, 701,
  662, 624, 589, 557, 526, 495, 468, 441, 417, 394, 370, 351, 331, 312, 295, 279, 263, 248, 234, 221, 209, 197, 185,
  176, 166, 156, 148, 140, 132, 0, 0, 0, 0, 0, 0, 0, 3921, 3705, 3489, 3304, 3119, 2933, 2779, 2625, 2470, 2331, 2208,
  2084, 1961, 1853, 1745, 1652, 1560, 1467, 1390, 1313, 1235, 1166, 1104, 1042, 981, 927, 873, 826, 780, 734, 695,
  657, 618, 583, 552, 521, 491, 464, 437, 413, 390, 367, 348, 329, 309, 292, 276, 261, 246, 232, 219, 207, 195, 184,
  174, 165, 155, 146, 138, 131, 0, 0, 0, 0, 0, 0, 0, 3886, 3671, 3457, 3274, 3090, 2907, 2754, 2601, 2448, 2310, 2188,
  2065, 1943, 1836, 1729, 1637, 1545, 1454, 1377, 1301, 1224, 1155, 1094, 1033, 972, 918, 865, 819, 773, 727, 689,
  651, 612, 578, 547, 517, 486, 459, 433, 410, 387, 364, 345, 326, 306, 289, 274, 259, 243, 230, 217, 205, 194, 182,
  173, 163, 153, 145, 137, 130, 0, 0, 0, 0, 0, 0, 0, 3851, 3638, 3426, 3244, 3062, 2880, 2729, 2577, 2426, 2289, 2168,
  2047, 1926, 1819, 1713, 1622, 1531, 1440, 1365, 1289, 1213, 1145, 1084, 1024, 963, 910, 857, 811, 766, 720, 683,
  645, 607, 573, 542, 512, 482, 455, 429, 406, 383, 360, 342, 323, 304, 287, 271, 256, 241, 228, 215, 203, 192, 180,
  171, 162, 152, 144, 136, 128, 6848, 6464, 6096, 5760, 5424, 5120, 4832, 4560, 4304, 4064, 3840, 3616, 3424, 3232,
  3048, 2880, 2712, 2560, 2416, 2280, 2152, 2032, 1920, 1808, 1712, 1616, 1524, 1440, 1356, 1280, 1208, 1140, 1076,
  1016, 960, 904, 856, 808, 762, 720, 678, 640, 604, 570, 538, 508, 480, 452, 428, 404, 381, 360, 339, 320, 302, 285,
  269, 254, 240, 226, 214, 202, 190, 180, 170, 160, 151, 143, 135, 127,
}
local PERIODS = {}
for index = 1, #period_table do
  PERIODS[index - 1] = period_table[index]
end
-- The period the instruments are recorded on, in the middle of the table.
local REFERENCE_PERIOD = 428
Sd1Replayer.REFERENCE_PERIOD = REFERENCE_PERIOD

---The table's period of an index (0 outside the table and in its gaps).
---@param index integer
---@return integer
function Sd1Replayer.table_period(index)
  return PERIODS[index] or 0
end

---@param value number
---@return integer
local function clamped_period(value)
  return math.max(0, math.min(PERIOD_MAXIMUM, value))
end

---@param value number
---@return integer
local function clamped_volume(value)
  return math.max(0, math.min(VOLUME_MAXIMUM, value))
end

---@return table
local function create_sample()
  local arpeggio = {}
  for index = 0, ARPEGGIO_SIZE - 1 do
    arpeggio[index] = 0
  end
  return {
    waveform = 0,
    arpeggio = arpeggio,
    attack_speed = 0,
    attack_maximum = 0,
    decay_speed = 0,
    decay_minimum = 0,
    sustain = 0,
    release_speed = 0,
    release_minimum = 0,
    phase_shift = 0,
    phase_speed = 0,
    finetune = 0,
    pitch_fall = 0,
    pointer = 0,
    length = 0,
    loop = 0,
    loop_pointer = 0,
    repeat_length = 0,
    volume = 0,
  }
end

---The song data starts at a position that a piece of the player's code holds.
---@param stream FcReader
---@return integer|nil position
---@return integer|nil version
local function find_song(stream)
  stream:set(0)
  while stream:available() > 8 do
    if stream:u16() == CODE_LEA then
      local displacement = stream:u16()
      if stream:u16() == CODE_ADD and stream:u16() == CODE_DISPLACEMENT then
        local version = displacement
        if displacement == CODE_0FFA_DISPLACEMENT then
          version = VERSION_0FFA
        elseif displacement == CODE_1444_DISPLACEMENT then
          version = VERSION_1444
        end
        return displacement + stream.pos - 6, version
      end
    end
  end
  return nil, nil
end

---@param data string
---@return table stream
local function reader_of(data)
  local bytes = {}
  for index = 1, #data do
    bytes[index - 1] = data:byte(index)
  end
  return FcParser.Reader.new(bytes, #data)
end

---Whether the data is a SidMon 1 song.
---@param data string
---@return boolean
function Sd1Replayer.is_sd1(data)
  return find_song(reader_of(data)) ~= nil
end

---@class Sd1Song

---Parses a SidMon 1 song.
---@param data string
---@return Sd1Song|nil song
---@return string|nil error
function Sd1Replayer.parse(data)
  local stream = reader_of(data)
  local position, version = find_song(stream)
  if not position then
    return nil, 'Not a SidMon 1 song (no SidMon player code found).'
  end
  local song = {
    version = version,
    tracks = {},
    track_pointers = { 0, 0, 0, 0 },
    pattern_pointers = {},
    patterns = {},
    samples = {},
    memory = {},
    memory_length = WAVE_LENGTH,
  }
  -- The first 32 bytes are an empty wave.
  for index = 0, WAVE_LENGTH - 1 do
    song.memory[index] = 0
  end

  local function store(length)
    local pointer = song.memory_length
    for offset = 0, length - 1 do
      song.memory[pointer + offset] = stream:available() > 0 and stream:s8() or 0
    end
    song.memory_length = pointer + math.max(0, length)
    return pointer
  end

  -- The note that plays the reference period without finetune.
  for index = 0, #period_table - 1 do
    if PERIODS[index] == REFERENCE_PERIOD then
      song.reference_note = song.reference_note or index
      if version == VERSION_1444 then
        song.reference_note = index
      end
    end
  end

  stream:set(position - 44)
  local start = stream:u32()
  for channel = 2, CHANNEL_COUNT do
    local value = (stream:u32() - start) / STEP_SIZE
    song.track_pointers[channel] = value >= 0 and math.floor(value) or math.ceil(value)
  end

  stream:set(position - 8)
  start = stream:u32()
  local length = stream:u32()
  if length < start then
    length = stream.length - position
  end
  local pattern_count = math.max(0, bit.rshift(length - start, 2))
  if length - start < 0 then
    pattern_count = 0
  end
  for index = 0, pattern_count - 1 do
    song.pattern_pointers[index] = 0
  end
  stream:set(position + start + 4)
  for index = 1, pattern_count - 1 do
    local pointer = math.floor(stream:u32() / ROW_SIZE)
    if pointer == 0 then
      for rest = index, pattern_count - 1 do
        song.pattern_pointers[rest] = nil
      end
      pattern_count = index
      break
    end
    song.pattern_pointers[index] = pointer
  end
  song.pattern_count = pattern_count

  stream:set(position - 44)
  start = stream:u32()
  stream:set(position - 28)
  length = math.floor((stream:u32() - start) / STEP_SIZE)
  stream:set(position + start)
  song.track_count = math.max(0, length)
  for index = 0, length - 1 do
    local pattern = stream:u32()
    if pattern >= pattern_count then
      pattern = 0
    end
    stream:s8()
    local transpose = stream:s8()
    if transpose < -TRANSPOSE_LIMIT or transpose > TRANSPOSE_LIMIT then
      transpose = 0
    end
    song.tracks[index] = { pattern = pattern, transpose = transpose }
  end

  stream:set(position - 24)
  start = stream:u32()
  local wave_bytes = stream:u32() - start
  stream:set(position + start)
  store(wave_bytes)
  local wave_count = bit.rshift(math.max(0, wave_bytes), 5)

  stream:set(position - 16)
  start = stream:u32()
  length = stream:u32() - start + WAVE_LIST_SIZE
  local default_lists = (wave_count + 2) * WAVE_LIST_SIZE
  local list_size = math.max(length, default_lists)
  song.wave_lists = {}
  for index = 0, list_size - 1 do
    song.wave_lists[index] = 0
  end
  song.wave_lists_length = list_size
  stream:set(position + start)
  -- By default every list plays its own wave for good.
  for index = 0, default_lists - 1, WAVE_LIST_SIZE do
    song.wave_lists[index] = index / WAVE_LIST_SIZE
    song.wave_lists[index + 1] = WAVE_LIST_END
    song.wave_lists[index + 2] = WAVE_LIST_END
    song.wave_lists[index + 3] = WAVE_LIST_SIZE
  end
  for index = WAVE_LIST_SIZE, length - 1 do
    song.wave_lists[index] = stream:u8()
  end

  stream:set(position - 20)
  stream:set(position + stream:u32())
  local mix1_source1 = stream:u32()
  local mix2_source1 = stream:u32()
  local mix1_source2 = stream:u32()
  local mix2_source2 = stream:u32()
  local mix1_destination = stream:u32()
  local mix2_destination = stream:u32()
  song.pattern_length = stream:u32()
  song.track_length = stream:u32()
  local speed = stream:u32()
  song.speed = speed ~= 0 and speed or DEFAULT_SPEED
  local mix1_speed = stream:u32()
  local mix2_speed = stream:u32()
  song.mix1_source1 = mix1_source1 > wave_count and 0 or mix1_source1
  song.mix2_source1 = mix2_source1 > wave_count and 0 or mix2_source1
  song.mix1_source2 = mix1_source2 > wave_count and 0 or mix1_source2
  song.mix2_source2 = mix2_source2 > wave_count and 0 or mix2_source2
  song.mix1_destination = mix1_destination
  song.mix2_destination = mix2_destination
  if mix1_destination > wave_count then
    mix1_speed = 0
  end
  if mix2_destination > wave_count then
    mix2_speed = 0
  end

  stream:set(position - 28)
  local instrument_start = stream:u32()
  local instrument_count = math.min(INSTRUMENT_LIMIT, bit.rshift(stream:u32() - instrument_start, 5))
  local list_length = instrument_count + 1
  song.instrument_count = instrument_count

  stream:set(position - 4)
  start = stream:u32()
  local sample_count, headers, data_start = 0, -1, 0
  if start == 1 then
    local embedded = nil
    for _, pointer_position in ipairs(EMBEDDED_POINTER_POSITIONS) do
      stream:set(pointer_position)
      if stream:u16() == EMBEDDED_POINTER_CODE then
        embedded = pointer_position
        break
      end
    end
    if not embedded then
      return nil, 'Unsupported SidMon 1 song (embedded samples not found).'
    end
    stream:set(embedded + 2)
    stream:set(embedded + 2 + stream:u16())
    for index, sample_length in ipairs(EMBEDDED_SAMPLE_LENGTHS) do
      local sample = create_sample()
      sample.waveform = FIRST_SAMPLE_WAVEFORM + index - 1
      sample.length = sample_length
      local before = stream.pos
      sample.pointer = store(sample_length)
      sample.repeat_length = EMBEDDED_SAMPLE_REPEAT
      sample.volume = EMBEDDED_SAMPLE_VOLUME
      song.samples[list_length + index - 1] = sample
      stream:set(before + sample_length + sample_length)
    end
    song.embedded_count = #EMBEDDED_SAMPLE_LENGTHS
  else
    stream:set(position + start)
    data_start = stream:u32()
    sample_count = bit.rshift(data_start, 5) + 15
    headers = stream.pos
    data_start = data_start + headers
    song.embedded_count = 0
  end

  song.samples[0] = create_sample()
  stream:set(position + instrument_start)
  for index = 1, list_length - 1 do
    local sample = create_sample()
    song.samples[index] = sample
    sample.waveform = stream:u32()
    for step = 0, ARPEGGIO_SIZE - 1 do
      sample.arpeggio[step] = stream:u8()
    end
    sample.attack_speed = stream:u8()
    sample.attack_maximum = stream:u8()
    sample.decay_speed = stream:u8()
    sample.decay_minimum = stream:u8()
    sample.sustain = stream:u8()
    stream:s8()
    sample.release_speed = stream:u8()
    sample.release_minimum = stream:u8()
    sample.phase_shift = stream:u8()
    sample.phase_speed = stream:u8()
    sample.finetune = stream:u8()
    sample.pitch_fall = stream:s8()
    if version == VERSION_1444 then
      sample.pitch_fall = sample.finetune
      sample.finetune = 0
    else
      if sample.finetune > FINETUNE_LIMIT then
        sample.finetune = 0
      end
      sample.finetune = sample.finetune * FINETUNE_STEP
    end
    if sample.phase_shift > wave_count then
      sample.phase_shift = 0
      sample.phase_speed = 0
    end
    if sample.waveform >= FIRST_SAMPLE_WAVEFORM then
      if headers < 0 or (sample_count > 15 and sample.waveform > sample_count) then
        if headers >= 0 then
          sample.waveform = 0
        end
      else
        local header = headers + (sample.waveform - FIRST_SAMPLE_WAVEFORM) * 32
        if header < stream.length then
          local instrument_position = stream.pos
          stream:set(header)
          local pointer = stream:u32()
          local loop = stream:u32()
          local finish = stream:u32()
          local repeat_length
          if loop == 0 or loop == 99999 or loop == 199999 or loop >= finish then
            loop = 0
            repeat_length = version == VERSION_0FFA and REPEAT_0FFA or REPEAT_DEFAULT
          else
            repeat_length = finish - loop
            loop = loop - pointer
          end
          sample.loop = loop
          sample.repeat_length = repeat_length
          sample.length = math.max(finish - pointer, loop + repeat_length)
          stream:set(data_start + pointer)
          sample.pointer = store(sample.length)
          sample.loop_pointer = (repeat_length < LOOP_SHORTEST or loop == 0) and 0 or sample.pointer + loop
          stream:set(instrument_position)
        end
      end
    elseif sample.waveform > wave_count then
      sample.waveform = 0
    end
  end

  stream:set(position - 12)
  start = stream:u32()
  length = math.floor((stream:u32() - start) / ROW_SIZE)
  stream:set(position + start)
  song.row_count = math.max(0, length)
  for index = 0, length - 1 do
    local row = { note = stream:u8(), sample = stream:u8(), effect = stream:u8(), parameter = stream:u8() }
    row.speed = stream:u8()
    if version == VERSION_1444 then
      if row.note > 0 and row.note < NOTE_HOLD then
        row.note = row.note + NOTE_1444_OFFSET
      end
      if row.effect > 0 and row.effect < NOTE_HOLD then
        row.effect = row.effect + NOTE_1444_OFFSET
      end
      if row.sample >= SAMPLE_1444_FIRST then
        row.sample = instrument_count + (row.sample - SAMPLE_1444_FIRST)
      end
    elseif row.sample > instrument_count then
      row.sample = 0
    end
    song.patterns[index] = row
  end

  if version == VERSION_1170 then
    mix1_speed = 0
    mix2_speed = 0
  end
  song.mix1_speed = mix1_speed
  song.mix2_speed = mix2_speed
  local plain = version == VERSION_1170 or version == VERSION_11C6 or version == VERSION_1444
  song.resets_note_timers = not plain
  song.inverts_mix_position = not plain
  -- Instruments the rows can address: the list and, after it, the embedded samples.
  song.sample_limit = list_length + song.embedded_count - 1
  return song
end

local EMPTY_ROW = { note = 0, sample = 0, effect = 0, parameter = 0, speed = 0 }
local EMPTY_STEP = { pattern = 0, transpose = 0 }

---@class Sd1Player
local Player = {}
Player.__index = Player

---@param song Sd1Song
---@return Sd1Player
function Sd1Replayer.new_player(song)
  local self = setmetatable({}, Player)
  self.song = song
  -- The replayer mixes its waves in place and an effect changes an instrument's attack: copies per player.
  self.memory = {}
  for index = 0, song.memory_length - 1 do
    self.memory[index] = song.memory[index]
  end
  self.samples = {}
  for index, sample in pairs(song.samples) do
    local copy = {}
    for key, value in pairs(sample) do
      copy[key] = value
    end
    self.samples[index] = copy
  end
  self.speed = song.speed
  self.tick = song.speed
  self.track_position = 1
  self.track_end = false
  self.pattern_position = -1
  self.pattern_end = false
  self.pattern_length = song.pattern_length
  self.mix1_counter = 0
  self.mix2_counter = 0
  self.mix1_position = 0
  self.mix2_position = 0
  self.audio_pointer = -1
  self.audio_length = 0
  self.first_row_played = false
  self.completed = false
  self.row_started = false
  self.position_started = false
  self.voices = {}
  self.channels = {}
  for channel = 1, CHANNEL_COUNT do
    local step = song.track_pointers[channel]
    local track = song.tracks[step]
    local row = song.pattern_pointers[track and track.pattern or 0] or 0
    local pattern_row = song.patterns[row]
    self.voices[channel] = {
      step = step,
      row = row,
      sample = pattern_row and pattern_row.sample or 0,
      sample_pointer = -1,
      sample_length = 0,
      note = 0,
      note_timer = 0,
      period = 0x9999,
      volume = 0,
      bend_to = 0,
      bend_speed = 0,
      arpeggio_counter = 0,
      envelope_counter = 0,
      pitch_counter = 0,
      pitch_fall_counter = 0,
      sustain_counter = 0,
      phase_timer = 0,
      phase_speed = 0,
      wave_position = 0,
      wave_list = 0,
      wave_timer = 0,
      wait_counter = 0,
      triggered = false,
    }
    self.channels[channel] = {
      enabled = true,
      pointer = 0,
      length = WAVE_LENGTH,
      period = 0x9999,
      volume = 0,
      started = false,
    }
  end
  return self
end

---@param index integer
---@return number
function Player:mem(index)
  return self.memory[index] or 0
end

---@param index integer
---@return table
function Player:sample_of(index)
  return self.samples[index] or self.samples[0]
end

---Plays a pattern row on a voice; the simulator of an instrument calls it directly.
---@param channel_index integer 1..4
---@param row table
---@param transpose integer
function Player:play_row(channel_index, row, transpose)
  local voice = self.voices[channel_index]
  local channel = self.channels[channel_index]
  local triggered = false
  if row.sample == 0 then
    if row.note ~= 0 then
      voice.note_timer = row.speed
      if voice.wait_counter ~= 0 then
        local sample = self:sample_of(voice.sample)
        self.audio_pointer = sample.pointer
        self.audio_length = sample.length
        voice.sample_pointer = sample.loop_pointer
        voice.sample_length = sample.repeat_length
        voice.wait_counter = 1
        channel.enabled = false
        triggered = true
      end
    end
  else
    local sample = self:sample_of(row.sample)
    if voice.wait_counter ~= 0 then
      channel.enabled = false
      voice.wait_counter = 0
    end
    if sample.waveform >= FIRST_SAMPLE_WAVEFORM then
      self.audio_pointer = sample.pointer
      self.audio_length = sample.length
      voice.sample_pointer = sample.loop_pointer
      voice.sample_length = sample.repeat_length
      voice.wait_counter = 1
    else
      voice.wave_position = 0
      voice.wave_list = sample.waveform
      local index = voice.wave_list * WAVE_LIST_SIZE
      self.audio_pointer = (self.song.wave_lists[index] or 0) * WAVE_LENGTH
      self.audio_length = WAVE_LENGTH
      voice.wave_timer = self.song.wave_lists[index + 1] or 0
    end
    voice.note_timer = row.speed
    voice.sample = row.sample
    voice.envelope_counter, voice.pitch_counter, voice.pitch_fall_counter = 0, 0, 0
    triggered = true
  end

  if row.note ~= 0 then
    voice.note_timer = row.speed
    if row.note ~= NOTE_HOLD then
      local sample = self:sample_of(voice.sample)
      voice.note = row.note + transpose
      voice.phase_speed = sample.phase_speed
      voice.bend_speed = 0
      voice.volume = 0
      voice.envelope_counter, voice.pitch_counter, voice.pitch_fall_counter = 0, 0, 0
      if row.effect == EFFECT_ATTACK then
        if row.parameter ~= 0 then
          sample.attack_speed = row.parameter
          sample.attack_maximum = row.parameter
          voice.wave_timer = 0
        end
      elseif row.effect == EFFECT_SPEED then
        self.speed = row.parameter
        voice.wave_timer = 0
      elseif row.effect == EFFECT_PATTERN_LENGTH then
        self.pattern_length = row.parameter
        voice.wave_timer = 0
      else
        voice.bend_to = row.effect + transpose
        voice.bend_speed = row.parameter
      end
      triggered = true
    end
  end
  voice.row = voice.row + 1
  voice.triggered = voice.triggered or triggered
end

---@param voice table
---@param channel_index integer
function Player:read_row(voice, channel_index)
  local song = self.song
  if self.pattern_end then
    if self.track_end then
      voice.step = song.track_pointers[channel_index]
    else
      voice.step = voice.step + 1
    end
    local track = song.tracks[voice.step] or EMPTY_STEP
    voice.row = song.pattern_pointers[track.pattern] or 0
    if song.resets_note_timers then
      voice.note_timer = 0
    end
  end
  if voice.note_timer == 0 then
    local step = song.tracks[voice.step] or EMPTY_STEP
    self:play_row(channel_index, song.patterns[voice.row] or EMPTY_ROW, step.transpose)
  else
    voice.note_timer = voice.note_timer - 1
  end
end

---One frame. `first_voice_row` plays a row on the first voice in this frame (for playing one instrument).
---@param play_patterns boolean
---@param first_voice_row table|nil
function Player:process_frame(play_patterns, first_voice_row)
  local reads_rows = play_patterns and self.tick == 0
  self.row_started = reads_rows
  self.position_started = reads_rows and (self.pattern_end or not self.first_row_played)
  if reads_rows then
    self.first_row_played = true
  end
  for index, voice in ipairs(self.voices) do
    voice.triggered = false
    self.channels[index].started = false
    self.audio_pointer = -1
    self.audio_length = 0
    if reads_rows then
      self:read_row(voice, index)
    end
    if first_voice_row and index == 1 then
      self:play_row(1, first_voice_row, 0)
    end
    self:process_voice(voice, self.channels[index])
  end

  self.track_end = false
  self.pattern_end = false
  if play_patterns then
    self.tick = self.tick + 1
    if self.tick > self.speed then
      self.tick = 0
      self.pattern_position = self.pattern_position + 1
      if self.pattern_position == self.pattern_length then
        self.pattern_position = 0
        self.pattern_end = true
        self.track_position = self.track_position + 1
        if self.track_position == self.song.track_length then
          self.track_position = 1
          self.track_end = true
          self.completed = true
        end
      end
    end
  end

  self:mix_waves()
  for index, voice in ipairs(self.voices) do
    if voice.wait_counter == 1 then
      voice.wait_counter = 2
    elseif voice.wait_counter == 2 then
      voice.wait_counter = 3
      self.channels[index].pointer = voice.sample_pointer
      self.channels[index].length = voice.sample_length
    end
  end
end

---@param voice table
---@param channel table
function Player:process_voice(voice, channel)
  local sample = self:sample_of(voice.sample)
  local volume = voice.volume
  local envelope = voice.envelope_counter
  if envelope == ENVELOPE_ATTACK then
    volume = volume + sample.attack_speed
    if volume > sample.attack_maximum then
      volume = sample.attack_maximum
      voice.envelope_counter = voice.envelope_counter + 2
    end
  elseif envelope == ENVELOPE_DECAY then
    volume = volume - sample.decay_speed
    if volume <= sample.decay_minimum or volume < LOWEST_COUNTER then
      volume = sample.decay_minimum
      voice.envelope_counter = voice.envelope_counter + 2
      voice.sustain_counter = sample.sustain
    end
  elseif envelope == ENVELOPE_SUSTAIN then
    voice.sustain_counter = voice.sustain_counter - 1
    if voice.sustain_counter == 0 or voice.sustain_counter == LOWEST_COUNTER then
      voice.envelope_counter = voice.envelope_counter + 2
    end
  elseif envelope == ENVELOPE_RELEASE then
    volume = volume - sample.release_speed
    if volume <= sample.release_minimum or volume < LOWEST_COUNTER then
      volume = sample.release_minimum
      voice.envelope_counter = ENVELOPE_END
    end
  end
  voice.volume = volume

  voice.arpeggio_counter = bit.band(voice.arpeggio_counter + 1, ARPEGGIO_SIZE - 1)
  local table_pitch =
    Sd1Replayer.table_period(sample.finetune + (sample.arpeggio[voice.arpeggio_counter] or 0) + voice.note)
  voice.period = table_pitch

  if voice.bend_speed ~= 0 then
    local target = Sd1Replayer.table_period(sample.finetune + voice.bend_to)
    local speed = -voice.bend_speed
    if speed < -128 then
      speed = bit.band(speed, 255)
    end
    voice.pitch_counter = voice.pitch_counter + speed
    voice.period = voice.period + voice.pitch_counter
    if (speed < 0 and voice.period <= target) or (speed > 0 and voice.period >= target) then
      voice.note = voice.bend_to
      voice.period = target
      voice.bend_speed = 0
      voice.pitch_counter = 0
    end
  end

  local phase = 0
  if sample.phase_shift ~= 0 then
    if voice.phase_speed ~= 0 then
      voice.phase_speed = voice.phase_speed - 1
    else
      voice.phase_timer = bit.band(voice.phase_timer + 1, WAVE_LENGTH - 1)
      phase = bit.arshift(self:mem(sample.phase_shift * WAVE_LENGTH + voice.phase_timer), 2)
    end
  end
  voice.pitch_fall_counter = voice.pitch_fall_counter - sample.pitch_fall
  if voice.pitch_fall_counter < LOWEST_COUNTER then
    voice.pitch_fall_counter = voice.pitch_fall_counter + 256
  end
  voice.period = voice.period + voice.pitch_fall_counter + phase

  if voice.wait_counter == 0 then
    if voice.wave_timer ~= 0 then
      voice.wave_timer = voice.wave_timer - 1
    elseif voice.wave_position < WAVE_LIST_SIZE then
      local index = voice.wave_list * WAVE_LIST_SIZE + voice.wave_position
      local value = self.song.wave_lists[index] or 0
      if value == WAVE_LIST_END then
        voice.wave_position = bit.band(self.song.wave_lists[index + 1] or 0, 254)
      else
        self.audio_pointer = value * WAVE_LENGTH
        voice.wave_timer = self.song.wave_lists[index + 1] or 0
        voice.wave_position = voice.wave_position + 2
      end
    end
  end
  if self.audio_pointer > -1 then
    channel.pointer = self.audio_pointer
  end
  -- A note outside the table (period 0) keeps the last period.
  if table_pitch ~= 0 then
    channel.period = clamped_period(voice.period)
  end
  if self.audio_length ~= 0 then
    channel.length = self.audio_length
  end
  channel.volume = clamped_volume(sample.volume ~= 0 and sample.volume or bit.arshift(volume, 2))
  if not channel.enabled then
    channel.enabled = true
    channel.started = true
  end
end

function Player:mix_waves()
  local song = self.song
  if song.mix1_speed ~= 0 then
    if self.mix1_counter == 0 then
      self.mix1_counter = song.mix1_speed
      self.mix1_position = bit.band(self.mix1_position + 1, WAVE_LENGTH - 1)
      self:mix(song.mix1_destination, song.mix1_source1, song.mix1_source2, self.mix1_position)
    end
    self.mix1_counter = self.mix1_counter - 1
  end
  if song.mix2_speed ~= 0 then
    if self.mix2_counter == 0 then
      self.mix2_counter = song.mix2_speed
      self.mix2_position = bit.band(self.mix2_position + 1, WAVE_LENGTH - 1)
      self:mix(song.mix2_destination, song.mix2_source1, song.mix2_source2, self.mix2_position)
    end
    self.mix2_counter = self.mix2_counter - 1
  end
  if song.inverts_mix_position then
    local index = self.mix1_position + WAVE_LENGTH
    self.memory[index] = -self:mem(index)
  end
end

---The average of a wave and a second one that rotates by `position`, into the destination wave.
function Player:mix(destination, source1, source2, position)
  local memory = self.memory
  local index = position
  for offset = WAVE_LENGTH - 1, 0, -1 do
    memory[destination * WAVE_LENGTH + offset] =
      bit.arshift(self:mem(source1 * WAVE_LENGTH + offset) + self:mem(source2 * WAVE_LENGTH + index), 1)
    index = bit.band(index - 1, WAVE_LENGTH - 1)
  end
end

return Sd1Replayer
