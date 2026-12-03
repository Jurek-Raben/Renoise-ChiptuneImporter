-- Delta Music 2 song loader and replayer without sound output: it keeps the state the conversion reads frame by frame
-- (wave, period, volume of the four channels).
--
-- Port of the Delta Music 2 player of Flod JS 2.1 (Christian Corti, Neoart) in the version of the WaveTableImporter
-- project (src/shared/deltaMusic/deltaMusicReplayer.ts), step by step. Its differences to Flod are kept: 32-bit sample
-- data offsets, noise in a buffer of its own, the song is complete when its last position has played, a volume table
-- read past its end gives silence. Tables are 0-based like the original.

local bit = require('bit')

local FcParser = require('fc.parser')

local Dm2Replayer = {}

local CHANNEL_COUNT = 4
local ID_POSITION = 3014
local ID = '.FNL'
local ARPEGGIO_POSITION = 3018
local ARPEGGIO_SIZE = 1024
local TRACKS_POSITION = 4042
local SAMPLE_OFFSET_COUNT = 128
local SAMPLE_DATA_OFFSET_COUNT = 8
local SAMPLE_OFFSETS_BEFORE_LAST = 254
local SAMPLE_OFFSETS_SIZE = 256
local BYTES_BEFORE_SAMPLE_OFFSETS = 64
local VOLUME_TABLE_SIZE = 15
local VIBRATO_TABLE_SIZE = 15
local LAST_TABLE_STEP = 12
local WAVE_TABLE_SIZE = 48
local TABLE_END = 0xff
local PATTERN_ROWS = 16
local ARPEGGIO_RESTART = -128
local ARPEGGIO_STEPS = 16
local DEFAULT_SPEED = 5
local VOLUME_MAXIMUM = 63
local MASTER_VOLUME_FULL = 64
local PERIOD_MAXIMUM = 65535
local CHANNEL_VOLUME_MAXIMUM = 64

Dm2Replayer.CHANNEL_COUNT = CHANNEL_COUNT
Dm2Replayer.PATTERN_ROWS = PATTERN_ROWS
Dm2Replayer.VOLUME_MAXIMUM = VOLUME_MAXIMUM
Dm2Replayer.MASTER_VOLUME_FULL = MASTER_VOLUME_FULL
-- The first bytes of the wave memory are overwritten with noise every frame: wave 0 plays noise.
Dm2Replayer.NOISE_LENGTH = 64

-- Effects of the pattern rows (Flod's numbering).
Dm2Replayer.EFFECT_SPEED = 0
Dm2Replayer.EFFECT_FILTER = 1
Dm2Replayer.EFFECT_BEND_UP = 2
Dm2Replayer.EFFECT_BEND_DOWN = 3
Dm2Replayer.EFFECT_PORTAMENTO = 4
Dm2Replayer.EFFECT_VOLUME_MAXIMUM = 5
Dm2Replayer.EFFECT_MASTER_VOLUME = 6
Dm2Replayer.EFFECT_ARPEGGIO = 7

local period_table = {
  0, 6848, 6464, 6096, 5760, 5424, 5120, 4832, 4560, 4304, 4064, 3840, 3616, 3424, 3232, 3048, 2880, 2712, 2560, 2416,
  2280, 2152, 2032, 1920, 1808, 1712, 1616, 1524, 1440, 1356, 1280, 1208, 1140, 1076, 1016, 960, 904, 856, 808, 762,
  720, 678, 640, 604, 570, 538, 508, 480, 452, 428, 404, 381, 360, 339, 320, 302, 285, 269, 254, 240, 226, 214, 202,
  190, 180, 170, 160, 151, 143, 135, 127, 120, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113, 113,
}

-- Period per note, 0-based: PERIODS[0] = 0 (no note), PERIODS[1..72] the notes, then the highest held.
local PERIODS = {}
for index = 1, #period_table do
  PERIODS[index - 1] = period_table[index]
end
local PERIOD_COUNT = #period_table
Dm2Replayer.PERIODS = PERIODS

---The table's period of a note number; numbers outside the table play its ends.
---@param index integer
---@return integer
function Dm2Replayer.table_period(index)
  return PERIODS[math.max(0, math.min(PERIOD_COUNT - 1, index))]
end

---@class Dm2Step
---@field pattern integer first row of the pattern (pattern number × 16)
---@field transpose integer

---@class Dm2Row
---@field note integer 0 = no note
---@field sample integer
---@field effect integer -1 = no effect
---@field parameter integer

---@class Dm2Sample
---@field index_in_song integer 0-based instrument number
---@field length integer
---@field loop integer
---@field repeat_length integer
---@field pointer integer
---@field loop_pointer integer
---@field volumes integer[] 0-based, steps of 3 bytes: speed, level, sustain
---@field vibratos integer[] 0-based, steps of 3 bytes: speed, length, sustain
---@field pitch_bend integer
---@field synth integer negative: a sample from the sample data; otherwise a synth instrument with a wave table
---@field index integer sample: index of the sample data; synth: frames per step of the wave table
---@field table integer[] 0-based wave numbers (a wave is 256 bytes of the memory); 0xff jumps or holds

---@class Dm2Song
---@field tracks Dm2Step[] 0-based
---@field patterns Dm2Row[] 0-based rows
---@field samples Dm2Sample[] 0-based instruments; the last one is an added silent one the voices start with
---@field instrument_count integer the song's own instruments (without the added one)
---@field memory table<integer, integer> waves and sample data (signed 8-bit), 0-based
---@field memory_length integer
---@field arpeggios integer[] 0-based
---@field track_pointers integer[] 1-based by channel
---@field track_lengths integer[]
---@field restarts integer[]

local EMPTY_ROW = { note = 0, sample = 0, effect = -1, parameter = 0 }

---@return Dm2Sample
local function empty_sample()
  local sample = {
    length = 0,
    loop = 0,
    repeat_length = 0,
    pointer = 0,
    loop_pointer = 0,
    volumes = {},
    vibratos = {},
    pitch_bend = 0,
    synth = 0,
    index = 0,
    table = {},
  }
  for index = 0, VOLUME_TABLE_SIZE - 1 do
    sample.volumes[index] = 0
  end
  for index = 0, VIBRATO_TABLE_SIZE - 1 do
    sample.vibratos[index] = 0
  end
  for index = 0, WAVE_TABLE_SIZE - 1 do
    sample.table[index] = 0
  end
  return sample
end

---Whether the data is a Delta Music 2 song.
---@param data string
---@return boolean
function Dm2Replayer.is_dm2(data)
  return data:sub(ID_POSITION + 1, ID_POSITION + #ID) == ID
end

---Parses a Delta Music 2 song.
---@param data string raw file contents
---@return Dm2Song|nil song
---@return string|nil error
function Dm2Replayer.parse(data)
  if not Dm2Replayer.is_dm2(data) then
    return nil, 'Not a Delta Music 2 song (no .FNL mark).'
  end
  local bytes = {}
  for index = 1, #data do
    bytes[index - 1] = data:byte(index)
  end
  local stream = FcParser.Reader.new(bytes, #data)
  local song = {
    tracks = {},
    patterns = {},
    samples = {},
    memory = {},
    memory_length = 0,
    arpeggios = {},
    track_pointers = { 0, 0, 0, 0 },
    track_lengths = { 0, 0, 0, 0 },
    restarts = { 0, 0, 0, 0 },
  }

  ---Appends bytes of the stream to the memory (zeros beyond its end) and returns where they start.
  local function store(length)
    local pointer = song.memory_length
    for offset = 0, length - 1 do
      song.memory[pointer + offset] = stream:available() > 0 and stream:s8() or 0
    end
    song.memory_length = pointer + math.max(0, length)
    return pointer
  end

  stream:set(TRACKS_POSITION)
  local total = 0
  for channel = 1, CHANNEL_COUNT do
    song.restarts[channel] = bit.rshift(stream:u16(), 1)
    song.track_lengths[channel] = bit.rshift(stream:u16(), 1)
    total = total + song.track_lengths[channel]
  end
  local pointer = total
  for channel = CHANNEL_COUNT, 2, -1 do
    pointer = pointer - song.track_lengths[channel]
    song.track_pointers[channel] = pointer
  end
  for index = 0, total - 1 do
    local pattern = stream:u8() * PATTERN_ROWS
    song.tracks[index] = { pattern = pattern, transpose = stream:s8() }
  end

  local row_count = bit.rshift(stream:u32(), 2)
  for index = 0, row_count - 1 do
    local note = stream:u8()
    local sample = stream:u8()
    local effect = stream:u8() - 1
    song.patterns[index] = { note = note, sample = sample, effect = effect, parameter = stream:u8() }
  end
  song.row_count = row_count

  stream:set(stream.pos + SAMPLE_OFFSETS_BEFORE_LAST)
  local end_offset = stream:u16()
  local header_position = stream.pos
  stream:set(stream.pos - SAMPLE_OFFSETS_SIZE)
  local offsets = { 0 }
  for _ = 1, SAMPLE_OFFSET_COUNT do
    local offset = stream:u16()
    if offset ~= end_offset then
      offsets[#offsets + 1] = offset
    end
  end
  for number, offset in ipairs(offsets) do
    stream:set(header_position + offset)
    local sample = empty_sample()
    sample.length = stream:u16() * 2
    sample.loop = stream:u16()
    sample.repeat_length = stream:u16() * 2
    for index = 0, VOLUME_TABLE_SIZE - 1 do
      sample.volumes[index] = stream:u8()
    end
    for index = 0, VIBRATO_TABLE_SIZE - 1 do
      sample.vibratos[index] = stream:u8()
    end
    sample.pitch_bend = stream:u16()
    sample.synth = stream:s8()
    sample.index = stream:u8()
    for index = 0, WAVE_TABLE_SIZE - 1 do
      sample.table[index] = stream:u8()
    end
    sample.index_in_song = number - 1
    song.samples[number - 1] = sample
  end
  song.instrument_count = #offsets

  -- Waves first: wave n is at memory n · 256.
  store(stream:u32())
  stream:set(stream.pos + BYTES_BEFORE_SAMPLE_OFFSETS)
  local data_offsets = {}
  for index = 0, SAMPLE_DATA_OFFSET_COUNT - 1 do
    data_offsets[index] = stream:u32()
  end
  local data_position = stream.pos
  for number = 0, song.instrument_count - 1 do
    local sample = song.samples[number]
    if sample.synth < 0 then
      stream:set(data_position + (data_offsets[sample.index] or 0))
      sample.pointer = store(sample.length)
      sample.loop_pointer = sample.pointer + sample.loop
    end
  end

  stream:set(ARPEGGIO_POSITION)
  for index = 0, ARPEGGIO_SIZE - 1 do
    song.arpeggios[index] = stream:s8()
  end

  -- The silent instrument the voices start with.
  local silent = empty_sample()
  silent.pointer = song.memory_length
  silent.loop_pointer = song.memory_length
  silent.length = 2
  silent.repeat_length = 2
  silent.index_in_song = song.instrument_count
  song.samples[song.instrument_count] = silent
  for index = 0, row_count - 1 do
    if song.patterns[index].sample > song.instrument_count then
      song.patterns[index].sample = 0
    end
  end

  return song
end

---Reads and parses a file.
---@param file_name string
---@return Dm2Song|nil song
---@return string|nil error
function Dm2Replayer.parse_file(file_name)
  local file, open_error = io.open(file_name, 'rb')
  if not file then
    return nil, 'Cannot open file: ' .. tostring(open_error)
  end
  local data = file:read('*a')
  file:close()
  return Dm2Replayer.parse(data)
end

---@class Dm2Channel
---@field enabled boolean
---@field pointer integer
---@field length integer
---@field period integer
---@field volume integer
---@field started boolean the DMA started in the last frame (Paula plays the sample from its start)

---@class Dm2Player
---@field song Dm2Song
---@field voices table[]
---@field channels Dm2Channel[]
---@field speed integer
---@field tick integer
---@field master_volume number 0..1
---@field completed boolean
---@field row_started boolean
---@field position_started boolean
local Player = {}
Player.__index = Player

---@param song Dm2Song
---@return Dm2Player
function Dm2Replayer.new_player(song)
  local self = setmetatable({}, Player)
  self.song = song
  self.speed = DEFAULT_SPEED
  self.tick = 1
  self.master_volume = 1
  self.completed = false
  self.row_started = false
  self.position_started = false
  self.voices = {}
  self.channels = {}
  for channel = 1, CHANNEL_COUNT do
    self.channels[channel] = { enabled = false, pointer = 0, length = 0, period = 0, volume = 0, started = false }
    self.voices[channel] = {
      sample = song.samples[song.instrument_count],
      track_pointer = song.track_pointers[channel],
      track_position = 0,
      track_length = song.track_lengths[channel],
      pattern_position = 0,
      restart = song.restarts[channel],
      step = nil,
      row = nil,
      note = 0,
      period = 0,
      final_period = 0,
      arpeggio_pointer = 0,
      arpeggio_position = 0,
      pitch_bend = 0,
      portamento = 0,
      table_counter = 0,
      table_position = 0,
      vibrato_counter = 0,
      vibrato_direction = 0,
      vibrato_position = 0,
      vibrato_period = 0,
      vibrato_sustain = 0,
      -- The part of vibrato_period that comes from the pattern's pitch bend (effects 2 / 3).
      pattern_bend_period = 0,
      volume = 0,
      volume_maximum = VOLUME_MAXIMUM,
      volume_position = 0,
      volume_sustain = 0,
      instrument = -1,
      wrapped = false,
    }
  end
  return self
end

---@param voice table
---@return integer
local function transpose_of(voice)
  return voice.step and voice.step.transpose or 0
end

---Starts a note of an instrument on a voice, as a pattern row does.
---@param channel_index integer 1..4
---@param note integer the row's note
---@param instrument integer 0-based
function Player:trigger_note(channel_index, note, instrument)
  local voice = self.voices[channel_index]
  local channel = self.channels[channel_index]
  channel.enabled = false
  voice.note = note
  voice.period = Dm2Replayer.table_period(note + transpose_of(voice))
  local sample = self.song.samples[instrument]
  voice.sample = sample
  voice.instrument = instrument
  if sample.synth < 0 then
    channel.pointer = sample.pointer
    channel.length = sample.length
  end
  voice.arpeggio_position = 0
  voice.table_counter = 0
  voice.table_position = 0
  voice.vibrato_counter = sample.vibratos[1]
  voice.vibrato_position = 0
  voice.vibrato_direction = 0
  voice.vibrato_period = 0
  voice.vibrato_sustain = sample.vibratos[2]
  voice.pattern_bend_period = 0
  voice.volume = 0
  voice.volume_position = 0
  voice.volume_sustain = 0
end

---@param voice table
---@param channel_index integer
function Player:read_row(voice, channel_index)
  local song = self.song
  if voice.pattern_position == 0 then
    voice.step = song.tracks[voice.track_pointer + voice.track_position]
    voice.track_position = voice.track_position + 1
    if voice.track_position == voice.track_length then
      voice.track_position = voice.restart
      voice.wrapped = true
    end
  end
  local row = (voice.step and song.patterns[voice.step.pattern + voice.pattern_position]) or EMPTY_ROW
  voice.row = row
  if row.note ~= 0 then
    self:trigger_note(channel_index, row.note, row.sample)
  end
  local effect, parameter = row.effect, row.parameter
  if effect == Dm2Replayer.EFFECT_SPEED then
    self.speed = bit.band(parameter, 15)
  elseif effect == Dm2Replayer.EFFECT_BEND_UP then
    voice.pitch_bend = -bit.band(parameter, 255)
  elseif effect == Dm2Replayer.EFFECT_BEND_DOWN then
    voice.pitch_bend = bit.band(parameter, 255)
  elseif effect == Dm2Replayer.EFFECT_PORTAMENTO then
    voice.portamento = parameter
  elseif effect == Dm2Replayer.EFFECT_VOLUME_MAXIMUM then
    voice.volume_maximum = bit.band(parameter, 63)
  elseif effect == Dm2Replayer.EFFECT_MASTER_VOLUME then
    self.master_volume = math.min(parameter, MASTER_VOLUME_FULL) / MASTER_VOLUME_FULL
  elseif effect == Dm2Replayer.EFFECT_ARPEGGIO then
    voice.arpeggio_pointer = bit.band(parameter, 63) * 16
  end
  voice.pattern_position = bit.band(voice.pattern_position + 1, PATTERN_ROWS - 1)
end

---@param voice table
---@param channel_index integer
---@param reads_row boolean
function Player:process_voice(voice, channel_index, reads_row)
  local channel = self.channels[channel_index]
  channel.started = false
  -- Paula latches the loop of a sample after its start (a synth instrument sets its wave below).
  if voice.sample.synth ~= 0 then
    channel.pointer = voice.sample.loop_pointer
    channel.length = voice.sample.repeat_length
  end
  if reads_row then
    self:read_row(voice, channel_index)
  end
  local sample = voice.sample

  if sample.synth >= 0 then
    if voice.table_counter ~= 0 then
      voice.table_counter = voice.table_counter - 1
    else
      voice.table_counter = sample.index
      local value = sample.table[voice.table_position] or TABLE_END
      if value == TABLE_END then
        voice.table_position = voice.table_position + 1
        value = sample.table[voice.table_position] or TABLE_END
        if value ~= TABLE_END then
          voice.table_position = value
          value = sample.table[voice.table_position] or TABLE_END
        end
      end
      if value ~= TABLE_END then
        channel.pointer = value * 256
        channel.length = sample.length
        voice.table_position = voice.table_position + 1
        if voice.table_position >= WAVE_TABLE_SIZE then
          voice.table_position = 0
        end
      end
    end
  end

  local vibrato_speed = sample.vibratos[voice.vibrato_position] or 0
  if voice.vibrato_direction ~= 0 then
    voice.vibrato_period = voice.vibrato_period - vibrato_speed
  else
    voice.vibrato_period = voice.vibrato_period + vibrato_speed
  end
  voice.vibrato_counter = voice.vibrato_counter - 1
  if voice.vibrato_counter == 0 then
    voice.vibrato_counter = sample.vibratos[voice.vibrato_position + 1] or 0
    voice.vibrato_direction = voice.vibrato_direction ~= 0 and 0 or 1
  end
  if voice.vibrato_sustain ~= 0 then
    voice.vibrato_sustain = voice.vibrato_sustain - 1
  else
    voice.vibrato_position = voice.vibrato_position + 3
    if voice.vibrato_position == VIBRATO_TABLE_SIZE then
      voice.vibrato_position = LAST_TABLE_STEP
    end
    voice.vibrato_sustain = sample.vibratos[voice.vibrato_position + 2] or 0
  end

  if voice.volume_sustain ~= 0 then
    voice.volume_sustain = voice.volume_sustain - 1
  elseif voice.volume_position >= VOLUME_TABLE_SIZE then
    -- The last step fell: the table is over and the note silent until the next one.
    voice.volume = 0
  else
    local speed = sample.volumes[voice.volume_position]
    local level = sample.volumes[voice.volume_position + 1]
    if level < voice.volume then
      voice.volume = voice.volume - speed
      if voice.volume < level then
        voice.volume = level
        voice.volume_position = voice.volume_position + 3
        voice.volume_sustain = sample.volumes[voice.volume_position - 1] or 0
      end
    else
      voice.volume = voice.volume + speed
      if voice.volume > level then
        voice.volume = level
        voice.volume_position = voice.volume_position + 3
        if voice.volume_position == VOLUME_TABLE_SIZE then
          voice.volume_position = LAST_TABLE_STEP
        end
        voice.volume_sustain = sample.volumes[voice.volume_position - 1] or 0
      end
    end
  end

  if voice.portamento ~= 0 then
    if voice.period < voice.final_period then
      voice.final_period = voice.final_period - voice.portamento
      if voice.final_period < voice.period then
        voice.final_period = voice.period
      end
    else
      voice.final_period = voice.final_period + voice.portamento
      if voice.final_period > voice.period then
        voice.final_period = voice.period
      end
    end
  end
  local arpeggios = self.song.arpeggios
  local arpeggio = arpeggios[voice.arpeggio_pointer + voice.arpeggio_position] or 0
  if arpeggio == ARPEGGIO_RESTART then
    voice.arpeggio_position = 0
    arpeggio = arpeggios[voice.arpeggio_pointer] or 0
  end
  voice.arpeggio_position = bit.band(voice.arpeggio_position + 1, ARPEGGIO_STEPS - 1)
  if voice.portamento == 0 then
    voice.final_period = Dm2Replayer.table_period(voice.note + transpose_of(voice) + arpeggio)
  end

  voice.vibrato_period = voice.vibrato_period + voice.pitch_bend - sample.pitch_bend
  voice.pattern_bend_period = voice.pattern_bend_period + voice.pitch_bend
  channel.period = math.max(0, math.min(PERIOD_MAXIMUM, voice.final_period + voice.vibrato_period))
  local level = bit.band(bit.rshift(voice.volume, 2), 63)
  channel.volume = math.min(CHANNEL_VOLUME_MAXIMUM, math.min(level, voice.volume_maximum))
  if not channel.enabled then
    channel.started = true
    channel.enabled = true
  end
end

---One frame (1/50 s). Without `play_patterns` only what was triggered sounds on.
---@param play_patterns boolean
function Player:process_frame(play_patterns)
  self.row_started = false
  self.position_started = false
  local reads_row = false
  if play_patterns then
    self.tick = self.tick - 1
    if self.tick < 0 then
      self.tick = self.speed
    end
    if self.tick == 0 then
      local first, all_wrapped, any = nil, true, false
      for _, voice in ipairs(self.voices) do
        if voice.track_length >= 1 then
          any = true
          first = first or voice
          all_wrapped = all_wrapped and voice.wrapped
        end
      end
      local position_starts = not any or first.pattern_position == 0
      if position_starts and all_wrapped then
        self.completed = true
        return
      end
      self.row_started = true
      self.position_started = position_starts
      reads_row = true
    end
  end
  for channel_index, voice in ipairs(self.voices) do
    if voice.track_length >= 1 then
      self:process_voice(voice, channel_index, reads_row)
    end
  end
end

return Dm2Replayer
