-- SoundMon (BP SoundMon 1, 2 and 3) song loader and replayer without sound output: it keeps the state the conversion
-- reads frame by frame.
--
-- Port of the SoundMon player of Flod JS 2.1 (Christian Corti, Neoart) in the version of the WaveTableImporter project
-- (src/shared/soundMon/soundMonReplayer.ts), step by step. Its differences to Flod are kept: reads outside the tables
-- give silence, a speed of 0 is ignored, the song is complete when a position comes back in the same state, and every
-- player changes the waves in a copy of the memory. Tables are 0-based like the original.

local bit = require('bit')

local FcParser = require('fc.parser')

local BpReplayer = {}

local CHANNEL_COUNT = 4
local VERSION_1 = 1
local VERSION_2 = 2
local VERSION_3 = 3
local ID_POSITION = 26
local TABLE_COUNT_POSITION = 29
local LENGTH_POSITION = 30
local INSTRUMENT_COUNT = 15
local SYNTH_MARK = 0xff
local NAME_LENGTH = 24
local PATTERN_ROWS = 16
local CHANGED_WAVE_LENGTH = 32
local SECOND_WAVE_OFFSET = 64
local NO_LOOP_REPEAT = 2
local SILENCE_LENGTH = 4
local DEFAULT_SPEED = 6
local TABLE_CENTER = 128
local ADSR_SHIFT = 2
local EG_SHIFT = 3
local VOLUME_SHIFT = 6
local NOTE_TO_PERIOD_INDEX = 35
local LEGATO_OPTION = 13
local NO_TRANSPOSE_OPTION = 10
local PERIOD_MAXIMUM = 65535
local VOLUME_MAXIMUM = 64

BpReplayer.CHANNEL_COUNT = CHANNEL_COUNT
BpReplayer.INSTRUMENT_COUNT = INSTRUMENT_COUNT
BpReplayer.NOTE_TO_PERIOD_INDEX = NOTE_TO_PERIOD_INDEX
-- Note of period 428 (Renoise C-4), in the middle of the table.
BpReplayer.REFERENCE_NOTE = 13

-- Options (effects) of the pattern rows.
local OPTION_ARPEGGIO = 0
local OPTION_VOLUME = 1
local OPTION_SPEED = 2
local OPTION_FILTER = 3
local OPTION_PORTAMENTO_UP = 4
local OPTION_PORTAMENTO_DOWN = 5
local OPTION_VIBRATO = 6
local OPTION_JUMP = 7
local OPTION_AUTO_SLIDE = 8
local OPTION_AUTO_ARPEGGIO = 9
local OPTION_CHANGE_EFFECT = 11
local OPTION_CHANGE_INVERSION = 13
local OPTION_NO_EG_RESET = 14
local OPTION_NO_EG_NO_ADSR_RESET = 15
BpReplayer.OPTION_FILTER = OPTION_FILTER

-- Wave effects of a synth instrument.
local FX_AVERAGING = 1
local FX_INVERSION = 2
local FX_BACKWARD_INVERSION = 3
local FX_TRANSFORM = 4
local FX_BACKWARD_TRANSFORM = 5
local FX_WAVE_CHANGE = 6

local period_table = {
  6848, 6464, 6080, 5760, 5440, 5120, 4832, 4576, 4320, 4064, 3840, 3616, 3424, 3232, 3040, 2880, 2720, 2560, 2416,
  2288, 2160, 2032, 1920, 1808, 1712, 1616, 1520, 1440, 1360, 1280, 1208, 1144, 1080, 1016, 960, 904, 856, 808, 760,
  720, 680, 640, 604, 572, 540, 508, 480, 452, 428, 404, 380, 360, 340, 320, 302, 286, 270, 254, 240, 226, 214, 202,
  190, 180, 170, 160, 151, 143, 135, 127, 120, 113, 107, 101, 95, 90, 85, 80, 76, 72, 68, 64, 60, 57,
}
local PERIODS = {}
for index = 1, #period_table do
  PERIODS[index - 1] = period_table[index]
end
local PERIOD_COUNT = #period_table
BpReplayer.PERIOD_COUNT = PERIOD_COUNT

local VIBRATO = { [0] = 0, 64, 128, 64, 0, -64, -128, -64 }

---Period of a note (the table holds notes -35..48).
---@param note integer
---@return integer
function BpReplayer.period_of(note)
  return PERIODS[math.max(0, math.min(PERIOD_COUNT - 1, note + NOTE_TO_PERIOD_INDEX))]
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

---JS `Math.trunc(a / b)`.
---@param a number
---@param b number
---@return integer
local function truncated_division(a, b)
  local value = a / b
  return value >= 0 and math.floor(value) or math.ceil(value)
end

---@param data string
---@return integer|nil
local function version_of(data)
  local id = data:sub(ID_POSITION + 1, ID_POSITION + 4)
  if id == 'BPSM' then
    return VERSION_1
  elseif id:sub(1, 3) == 'V.2' then
    return VERSION_2
  elseif id:sub(1, 3) == 'V.3' then
    return VERSION_3
  end
  return nil
end

---Whether the data is a SoundMon song.
---@param data string
---@return boolean
function BpReplayer.is_bp(data)
  return version_of(data) ~= nil
end

---@return table
local function create_sample()
  return {
    synth = false,
    pointer = -1,
    length = 0,
    loop = 0,
    loop_pointer = 0,
    repeat_length = NO_LOOP_REPEAT,
    volume = 0,
    adsr_control = 0,
    adsr_table = 0,
    adsr_length = 0,
    adsr_speed = 0,
    lfo_control = 0,
    lfo_table = 0,
    lfo_depth = 0,
    lfo_length = 0,
    lfo_delay = 0,
    lfo_speed = 0,
    eg_control = 0,
    eg_table = 0,
    eg_length = 0,
    eg_delay = 0,
    eg_speed = 0,
    fx_control = 0,
    fx_delay = 0,
    fx_speed = 0,
    mod_control = 0,
    mod_table = 0,
    mod_length = 0,
    mod_delay = 0,
    mod_speed = 0,
  }
end

---@class BpSong
---@field version integer
---@field length integer number of positions
---@field tracks table[] 0-based steps (4 per position): pattern, sound_transpose, transpose
---@field patterns table[] 0-based rows: note (signed), sample, effect, parameter (signed)
---@field samples table[] instruments 1..15; 0 is an added silent one
---@field instrument_count integer 15
---@field memory table<integer, integer> tables and waves, sample data, a short silence (signed 8-bit), 0-based
---@field memory_length integer
---@field silence_pointer integer

---Parses a SoundMon song.
---@param data string
---@return BpSong|nil song
---@return string|nil error
function BpReplayer.parse(data)
  local version = version_of(data)
  if not version then
    return nil, 'Not a SoundMon song (no BPSM, V.2 or V.3 mark).'
  end
  local bytes = {}
  for index = 1, #data do
    bytes[index - 1] = data:byte(index)
  end
  local stream = FcParser.Reader.new(bytes, #data)
  local song = {
    version = version,
    tracks = {},
    patterns = {},
    samples = { [0] = create_sample() },
    instrument_count = INSTRUMENT_COUNT,
    memory = {},
    memory_length = 0,
  }

  local function store(length)
    local pointer = song.memory_length
    for offset = 0, length - 1 do
      song.memory[pointer + offset] = stream:available() > 0 and stream:s8() or 0
    end
    song.memory_length = pointer + math.max(0, length)
    return pointer
  end

  stream:set(TABLE_COUNT_POSITION)
  -- Flod reads the number of tables only from versions 2 and 3; version 1 keeps 0 tables (not checked with a song).
  local table_count = version == VERSION_1 and 0 or stream:u8()
  stream:set(LENGTH_POSITION)
  song.length = stream:u16()

  for index = 1, INSTRUMENT_COUNT do
    local sample = create_sample()
    if stream:u8() == SYNTH_MARK then
      sample.synth = true
      sample.pointer = stream:u8() * 64
      sample.length = stream:u16() * 2
      sample.adsr_control = stream:u8()
      sample.adsr_table = stream:u8() * 64
      sample.adsr_length = stream:u16()
      sample.adsr_speed = stream:u8()
      sample.lfo_control = stream:u8()
      sample.lfo_table = stream:u8() * 64
      sample.lfo_depth = stream:u8()
      sample.lfo_length = stream:u16()
      if version < VERSION_3 then
        stream:s8()
        sample.lfo_delay = stream:u8()
        sample.lfo_speed = stream:u8()
        sample.eg_control = stream:u8()
        sample.eg_table = stream:u8() * 64
        stream:s8()
        sample.eg_length = stream:u16()
        stream:s8()
        sample.eg_delay = stream:u8()
        sample.eg_speed = stream:u8()
        sample.fx_speed = 1
        sample.mod_speed = 1
        sample.volume = stream:u8()
        stream:set(stream.pos + 6)
      else
        sample.lfo_delay = stream:u8()
        sample.lfo_speed = stream:u8()
        sample.eg_control = stream:u8()
        sample.eg_table = stream:u8() * 64
        sample.eg_length = stream:u16()
        sample.eg_delay = stream:u8()
        sample.eg_speed = stream:u8()
        sample.fx_control = stream:u8()
        sample.fx_speed = stream:u8()
        sample.fx_delay = stream:u8()
        sample.mod_control = stream:u8()
        sample.mod_table = stream:u8() * 64
        sample.mod_speed = stream:u8()
        sample.mod_delay = stream:u8()
        sample.volume = stream:u8()
        sample.mod_length = stream:u16()
      end
    else
      stream:set(stream.pos + NAME_LENGTH - 1)
      sample.length = stream:u16() * 2
      if sample.length ~= 0 then
        sample.loop = stream:u16()
        sample.repeat_length = stream:u16() * 2
        sample.volume = stream:u16()
        if sample.loop + sample.repeat_length >= sample.length then
          sample.repeat_length = sample.length - sample.loop
        end
      else
        stream:set(stream.pos + 6)
      end
    end
    song.samples[index] = sample
  end

  local step_count = song.length * 4
  local highest_pattern = 0
  for index = 0, step_count - 1 do
    local pattern = stream:u16()
    local sound_transpose = stream:s8()
    song.tracks[index] = { pattern = pattern, sound_transpose = sound_transpose, transpose = stream:s8() }
    highest_pattern = math.max(highest_pattern, pattern)
  end

  local row_count = highest_pattern * PATTERN_ROWS
  for index = 0, row_count - 1 do
    local note = stream:s8()
    local value = stream:u8()
    song.patterns[index] = {
      note = note,
      sample = bit.rshift(bit.band(value, 0xf0), 4),
      effect = bit.band(value, 0x0f),
      parameter = stream:s8(),
    }
  end

  store(table_count * 64)
  for index = 1, INSTRUMENT_COUNT do
    local sample = song.samples[index]
    if not sample.synth and sample.length ~= 0 then
      sample.pointer = store(sample.length)
      sample.loop_pointer = sample.pointer + sample.loop
    end
  end
  song.silence_pointer = song.memory_length
  for offset = 0, SILENCE_LENGTH - 1 do
    song.memory[song.memory_length + offset] = 0
  end
  song.memory_length = song.memory_length + SILENCE_LENGTH
  return song
end

local EMPTY_ROW = { note = 0, sample = 0, effect = -1, parameter = 0 }
local EMPTY_STEP = { pattern = 0, sound_transpose = 0, transpose = 0 }

---@class BpPlayer
local Player = {}
Player.__index = Player

---@param song BpSong
---@return BpPlayer
function BpReplayer.new_player(song)
  local self = setmetatable({}, Player)
  self.song = song
  -- The replayer changes its waves in place: a copy per player.
  self.memory = {}
  for index = 0, song.memory_length - 1 do
    self.memory[index] = song.memory[index]
  end
  self.buffer = {}
  for index = 0, CHANNEL_COUNT * CHANGED_WAVE_LENGTH - 1 do
    self.buffer[index] = 0
  end
  self.speed = DEFAULT_SPEED
  self.tick = 1
  self.track_position = 0
  self.pattern_position = 0
  self.next_position = 0
  self.jump_pending = false
  self.repeat_counter = 0
  self.arpeggio_counter = 1
  self.vibrato_position = 0
  self.played_positions = {}
  self.played_count = 0
  self.loop_target = nil
  self.completed = false
  self.row_started = false
  self.position_started = false
  self.filter_commands = 0
  self.channels = {}
  self.voices = {}
  for channel = 1, CHANNEL_COUNT do
    self.channels[channel] = { enabled = false, pointer = 0, length = 0, period = 0, volume = 0, started = false }
    self.voices[channel] = {
      enabled = false,
      restart = false,
      note = 0,
      period = 0,
      sample = 0,
      sample_pointer = song.silence_pointer,
      sample_length = NO_LOOP_REPEAT,
      synth = false,
      synth_pointer = -1,
      arpeggio = 0,
      auto_arpeggio = 0,
      auto_slide = 0,
      vibrato = 0,
      volume = 0,
      volume_default = false,
      adsr_control = 0,
      adsr_pointer = 0,
      adsr_counter = 0,
      lfo_control = 0,
      lfo_pointer = 0,
      lfo_counter = 0,
      eg_control = 0,
      eg_pointer = 0,
      eg_counter = 0,
      eg_value = 0,
      fx_control = 0,
      fx_counter = 0,
      mod_control = 0,
      mod_pointer = 0,
      mod_counter = 0,
    }
  end
  return self
end

---@param index integer 0-based channel
---@return table
function Player:step_of(index)
  return self.song.tracks[self.track_position * 4 + index] or EMPTY_STEP
end

---@param index integer
---@return integer
function Player:mem(index)
  return self.memory[index] or 0
end

---@param voice table
---@param channel table
---@param voice_index integer 0-based
function Player:process_voice(voice, channel, voice_index)
  voice.period = voice.period + voice.auto_slide
  if voice.vibrato ~= 0 then
    channel.period =
      clamped_period(voice.period + truncated_division(VIBRATO[self.vibrato_position], voice.vibrato))
  else
    channel.period = clamped_period(voice.period)
  end
  channel.pointer = voice.sample_pointer
  channel.length = voice.sample_length

  if voice.arpeggio ~= 0 or voice.auto_arpeggio ~= 0 then
    local note = voice.note
    if self.arpeggio_counter == 0 then
      note = note + bit.rshift(bit.band(voice.arpeggio, 0xf0), 4) + bit.rshift(bit.band(voice.auto_arpeggio, 0xf0), 4)
    elseif self.arpeggio_counter == 1 then
      note = note + bit.band(voice.arpeggio, 0x0f) + bit.band(voice.auto_arpeggio, 0x0f)
    end
    voice.period = BpReplayer.period_of(note)
    channel.period = voice.period
    voice.restart = false
  end

  if not voice.synth or voice.sample < 0 then
    return
  end
  local sample = self.song.samples[voice.sample] or self.song.samples[0]

  if voice.adsr_control ~= 0 then
    voice.adsr_counter = voice.adsr_counter - 1
    if voice.adsr_counter == 0 then
      voice.adsr_counter = sample.adsr_speed
      local level = bit.arshift(TABLE_CENTER + self:mem(sample.adsr_table + voice.adsr_pointer), ADSR_SHIFT)
      channel.volume = clamped_volume(bit.arshift(level * voice.volume, VOLUME_SHIFT))
      voice.adsr_pointer = voice.adsr_pointer + 1
      if voice.adsr_pointer == sample.adsr_length then
        voice.adsr_pointer = 0
        if voice.adsr_control == 1 then
          voice.adsr_control = 0
        end
      end
    end
  end

  if voice.lfo_control ~= 0 then
    voice.lfo_counter = voice.lfo_counter - 1
    if voice.lfo_counter == 0 then
      voice.lfo_counter = sample.lfo_speed
      local value = self:mem(sample.lfo_table + voice.lfo_pointer)
      if sample.lfo_depth ~= 0 then
        value = truncated_division(value, sample.lfo_depth)
      end
      channel.period = clamped_period(voice.period + value)
      voice.lfo_pointer = voice.lfo_pointer + 1
      if voice.lfo_pointer == sample.lfo_length then
        voice.lfo_pointer = 0
        if voice.lfo_control == 1 then
          voice.lfo_control = 0
        end
      end
    end
  end

  if voice.synth_pointer < 0 then
    return
  end
  self:process_wave(voice, sample, voice_index)
end

---Wraps a value to signed 8 bits (the memory holds bytes).
---@param value integer
---@return integer
local function byte_value(value)
  value = bit.band(value, 255)
  return value > 127 and value - 256 or value
end

---The envelope, effect and modulation of a synth instrument change its wave in the memory.
---@param voice table
---@param sample table
---@param voice_index integer 0-based
function Player:process_wave(voice, sample, voice_index)
  local memory = self.memory
  local buffer = self.buffer
  local buffer_start = voice_index * CHANGED_WAVE_LENGTH
  local wave_start = voice.synth_pointer
  local wave_end = wave_start + CHANGED_WAVE_LENGTH

  if voice.eg_control ~= 0 then
    voice.eg_counter = voice.eg_counter - 1
    if voice.eg_counter == 0 then
      voice.eg_counter = sample.eg_speed
      local previous = voice.eg_value
      voice.eg_value = bit.arshift(TABLE_CENTER + self:mem(sample.eg_table + voice.eg_pointer), EG_SHIFT)
      if voice.eg_value ~= previous then
        local source = buffer_start + previous
        local target = wave_start + previous
        if voice.eg_value < previous then
          local finish = target - (previous - voice.eg_value)
          while target > finish do
            target = target - 1
            source = source - 1
            memory[target] = buffer[source] or 0
          end
        else
          local finish = target + (voice.eg_value - previous)
          while target < finish do
            memory[target] = byte_value(-(buffer[source] or 0))
            target = target + 1
            source = source + 1
          end
        end
      end
      voice.eg_pointer = voice.eg_pointer + 1
      if voice.eg_pointer == sample.eg_length then
        voice.eg_pointer = 0
        if voice.eg_control == 1 then
          voice.eg_control = 0
        end
      end
    end
  end

  -- Moves every byte of the wave towards a reference by the effect's speed.
  local function move_towards(reference_of)
    for offset = 0, CHANGED_WAVE_LENGTH - 1 do
      local reference = reference_of(offset)
      local value = memory[wave_start + offset] or 0
      if reference < value then
        memory[wave_start + offset] = byte_value(value - sample.fx_speed)
      elseif reference > value then
        memory[wave_start + offset] = byte_value(value + sample.fx_speed)
      end
    end
  end
  local fx = voice.fx_control
  if fx == FX_AVERAGING then
    voice.fx_counter = voice.fx_counter - 1
    if voice.fx_counter == 0 then
      voice.fx_counter = sample.fx_speed
      local value = wave_start > 0 and (memory[wave_start - 1] or 0) or 0
      for target = wave_start, wave_end - 1 do
        value = bit.arshift(value + (memory[target + 1] or 0), 1)
        memory[target] = value
      end
    end
  elseif fx == FX_INVERSION then
    move_towards(function(offset)
      return buffer[buffer_start + CHANGED_WAVE_LENGTH - 1 - offset] or 0
    end)
  elseif fx == FX_BACKWARD_INVERSION or fx == FX_BACKWARD_TRANSFORM then
    move_towards(function(offset)
      return buffer[buffer_start + offset] or 0
    end)
  elseif fx == FX_TRANSFORM then
    move_towards(function(offset)
      return memory[wave_start + SECOND_WAVE_OFFSET + offset] or 0
    end)
  elseif fx == FX_WAVE_CHANGE then
    voice.fx_counter = voice.fx_counter - 1
    if voice.fx_counter == 0 then
      voice.fx_control = 0
      voice.fx_counter = 1
      for offset = 0, CHANGED_WAVE_LENGTH - 1 do
        memory[wave_start + offset] = memory[wave_start + SECOND_WAVE_OFFSET + offset] or 0
      end
    end
  end

  if voice.mod_control ~= 0 then
    voice.mod_counter = voice.mod_counter - 1
    if voice.mod_counter == 0 then
      voice.mod_counter = sample.mod_speed
      memory[wave_start + CHANGED_WAVE_LENGTH] = self:mem(sample.mod_table + voice.mod_pointer)
      voice.mod_pointer = voice.mod_pointer + 1
      if voice.mod_pointer == sample.mod_length then
        voice.mod_pointer = 0
        if voice.mod_control == 1 then
          voice.mod_control = 0
        end
      end
    end
  end
end

---@param voice_index integer 0-based
---@param row table
---@param step table
function Player:apply_row(voice_index, row, step)
  local voice = self.voices[voice_index + 1]
  local channel = self.channels[voice_index + 1]
  local version = self.song.version
  local option = row.effect
  local parameter = row.parameter
  voice.enabled = false

  if row.note ~= 0 then
    voice.auto_arpeggio = 0
    voice.auto_slide = 0
    voice.vibrato = 0
    local note = row.note
    if option ~= NO_TRANSPOSE_OPTION or bit.band(parameter, 0xf0) == 0 then
      note = row.note + step.transpose
    end
    voice.note = note
    voice.period = BpReplayer.period_of(note)
    if option < LEGATO_OPTION then
      voice.restart = true
      voice.volume_default = true
    else
      voice.restart = false
    end
    local instrument = row.sample == 0 and voice.sample or row.sample
    if option ~= NO_TRANSPOSE_OPTION or bit.band(parameter, 0x0f) == 0 then
      instrument = instrument + step.sound_transpose
    end
    if option < LEGATO_OPTION and (not voice.synth or voice.sample ~= instrument) then
      voice.sample = instrument
      voice.enabled = true
    end
  end

  if option == OPTION_ARPEGGIO then
    voice.arpeggio = parameter
  elseif option == OPTION_VOLUME then
    voice.volume = parameter
    voice.volume_default = false
    if version < VERSION_3 or not voice.synth then
      channel.volume = clamped_volume(voice.volume)
    end
  elseif option == OPTION_SPEED then
    if parameter > 0 then
      self.speed = parameter
      self.tick = parameter
    end
  elseif option == OPTION_FILTER then
    self.filter_commands = self.filter_commands + 1
  elseif option == OPTION_PORTAMENTO_UP then
    voice.period = voice.period - parameter
    voice.arpeggio = 0
  elseif option == OPTION_PORTAMENTO_DOWN then
    voice.period = voice.period + parameter
    voice.arpeggio = 0
  elseif option == OPTION_VIBRATO then
    if version == VERSION_3 then
      voice.vibrato = parameter
    else
      self.repeat_counter = parameter
    end
  elseif option == OPTION_JUMP then
    if version == VERSION_3 then
      self.next_position = parameter
      self.jump_pending = true
    elseif self.repeat_counter == 0 then
      self.track_position = parameter
    end
  elseif option == OPTION_AUTO_SLIDE then
    voice.auto_slide = parameter
  elseif option == OPTION_AUTO_ARPEGGIO then
    voice.auto_arpeggio = parameter
    if version == VERSION_3 then
      voice.adsr_pointer = 0
      if voice.adsr_control == 0 then
        voice.adsr_control = 1
      end
    end
  elseif option == OPTION_CHANGE_EFFECT then
    voice.fx_control = parameter
  elseif option == OPTION_CHANGE_INVERSION then
    voice.auto_arpeggio = parameter
    voice.fx_control = bit.bxor(voice.fx_control, 1)
    voice.adsr_pointer = 0
    if voice.adsr_control == 0 then
      voice.adsr_control = 1
    end
  elseif option == OPTION_NO_EG_RESET then
    voice.auto_arpeggio = parameter
    voice.adsr_pointer = 0
    if voice.adsr_control == 0 then
      voice.adsr_control = 1
    end
  elseif option == OPTION_NO_EG_NO_ADSR_RESET then
    voice.auto_arpeggio = parameter
  end
end

---Puts the changed waves of restarting voices back, then starts their instruments.
function Player:start_voices()
  local memory = self.memory
  for voice_index, voice in ipairs(self.voices) do
    local channel = self.channels[voice_index]
    if voice.enabled then
      channel.enabled = false
      voice.enabled = false
    end
    if voice.restart and voice.synth_pointer >= 0 then
      local buffer_start = (voice_index - 1) * CHANGED_WAVE_LENGTH
      for offset = 0, CHANGED_WAVE_LENGTH - 1 do
        memory[voice.synth_pointer + offset] = self.buffer[buffer_start + offset]
      end
      voice.synth_pointer = -1
    end
  end

  for voice_index, voice in ipairs(self.voices) do
    if voice.restart and voice.sample >= 0 then
      local channel = self.channels[voice_index]
      channel.period = clamped_period(voice.period)
      voice.restart = false
      local sample = self.song.samples[voice.sample] or self.song.samples[0]
      if sample.synth then
        voice.synth = true
        voice.eg_value = 0
        voice.adsr_pointer, voice.lfo_pointer, voice.eg_pointer, voice.mod_pointer = 0, 0, 0, 0
        voice.adsr_counter = 1
        voice.lfo_counter = sample.lfo_delay + 1
        voice.eg_counter = sample.eg_delay + 1
        voice.fx_counter = sample.fx_delay + 1
        voice.mod_counter = sample.mod_delay + 1
        voice.adsr_control = sample.adsr_control
        voice.lfo_control = sample.lfo_control
        voice.eg_control = sample.eg_control
        voice.fx_control = sample.fx_control
        voice.mod_control = sample.mod_control
        voice.sample_pointer = sample.pointer
        voice.sample_length = sample.length
        channel.pointer = sample.pointer
        channel.length = sample.length
        if voice.adsr_control ~= 0 then
          local level = bit.arshift(TABLE_CENTER + self:mem(sample.adsr_table), ADSR_SHIFT)
          if voice.volume_default then
            voice.volume = sample.volume
            voice.volume_default = false
          end
          channel.volume = clamped_volume(bit.arshift(level * voice.volume, VOLUME_SHIFT))
        else
          channel.volume = clamped_volume(voice.volume_default and sample.volume or voice.volume)
        end
        if voice.eg_control ~= 0 or voice.fx_control ~= 0 or voice.mod_control ~= 0 then
          voice.synth_pointer = sample.pointer
          local buffer_start = (voice_index - 1) * CHANGED_WAVE_LENGTH
          for offset = 0, CHANGED_WAVE_LENGTH - 1 do
            self.buffer[buffer_start + offset] = self:mem(voice.synth_pointer + offset)
          end
        end
      else
        voice.synth = false
        voice.lfo_control = 0
        if sample.pointer < 0 then
          voice.sample_pointer = self.song.silence_pointer
          voice.sample_length = NO_LOOP_REPEAT
        else
          channel.pointer = sample.pointer
          channel.volume = clamped_volume(voice.volume_default and sample.volume or voice.volume)
          if sample.repeat_length ~= NO_LOOP_REPEAT then
            voice.sample_pointer = sample.loop_pointer
            voice.sample_length = sample.repeat_length
            channel.length = sample.repeat_length
          else
            voice.sample_pointer = self.song.silence_pointer
            voice.sample_length = NO_LOOP_REPEAT
            channel.length = sample.length
          end
        end
      end
      if not channel.enabled then
        channel.enabled = true
        channel.started = true
      end
      voice.enabled = true
      voice.started = true
    end
  end
end

---One frame (1/50 s). Without `play_patterns` only what was started sounds on. `row` starts a note on voice 1.
---@param play_patterns boolean
---@param row table|nil
function Player:process_frame(play_patterns, row)
  self.row_started = false
  self.position_started = false
  for index, voice in ipairs(self.voices) do
    self.channels[index].started = false
    voice.started = false
  end
  self.arpeggio_counter = bit.band(self.arpeggio_counter - 1, 3)
  self.vibrato_position = bit.band(self.vibrato_position + 1, 7)
  for index, voice in ipairs(self.voices) do
    self:process_voice(voice, self.channels[index], index - 1)
  end

  if row then
    self:apply_row(0, row, EMPTY_STEP)
    self:start_voices()
  elseif play_patterns then
    self.tick = self.tick - 1
    if self.tick == 0 then
      self.tick = self.speed
      if self.pattern_position == 0 then
        -- Position comes back in the same state: the song has come round.
        local state = self.track_position .. ':' .. self.repeat_counter
        local played = self.played_positions[state]
        if played then
          self.loop_target = played
          self.completed = true
          return
        end
        self.played_positions[state] = self.played_count
        self.played_count = self.played_count + 1
        self.position_started = true
      end
      self.row_started = true
      for index = 0, CHANNEL_COUNT - 1 do
        local step = self:step_of(index)
        local row_index = self.pattern_position + (step.pattern - 1) * PATTERN_ROWS
        local pattern_row = self.song.patterns[row_index] or EMPTY_ROW
        self.voices[index + 1].row = pattern_row
        self.voices[index + 1].step = step
        self:apply_row(index, pattern_row, step)
      end
      if self.jump_pending then
        self.track_position = self.next_position
        self.pattern_position = 0
        self.jump_pending = false
      else
        self.pattern_position = self.pattern_position + 1
        if self.pattern_position == PATTERN_ROWS then
          self.pattern_position = 0
          self.track_position = self.track_position + 1
          if self.track_position == self.song.length then
            self.track_position = 0
          end
        end
      end
      self:start_voices()
    end
  end
end

return BpReplayer
