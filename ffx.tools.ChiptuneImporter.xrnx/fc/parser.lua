-- Future Composer song parser (FC 1.0..1.3 "SMOD" and FC 1.4 "FC14"). Port of the loader of the Future Composer
-- player of Flod JS 2.1 (Christian Corti, Neoart) in the version of the WaveTableImporter project
-- (src/shared/fc/fcReplayer.ts, `FcSong`): the sample packs of FC 1.4 are read sequentially (Flod's offset `total`
-- started undefined there).
--
-- All byte tables are 0-based like the original memory (`bytes[0]` is the first byte). Reads beyond a table return 0
-- (the TypeScript port would throw there).

local Waves = require('fc.waves_data')

local FcParser = {}

FcParser.VERSION_10 = 1
FcParser.VERSION_14 = 2

FcParser.SEQUENCE_LINE_SIZE = 13
-- Volume and frequency sequences are 64 bytes each, after an 8-byte default sequence the loader puts first.
FcParser.SEQUENCE_OFFSET = 8
FcParser.SEQUENCE_END = 0xe1
FcParser.SAMPLE_COUNT = 10
FcParser.WAVE_BASE = 10
FcParser.PACK_SAMPLE_BASE = 100

local BUILT_IN_WAVE_COUNT = 47
local WAVE_END = 90

---@class FcReader
---@field bytes table<integer, integer> 0-based unsigned bytes
---@field length integer
---@field pos integer 0-based read position
local Reader = {}
Reader.__index = Reader

---@param bytes table<integer, integer>
---@param length integer
---@return FcReader
function Reader.new(bytes, length)
  return setmetatable({ bytes = bytes, length = length, pos = 0 }, Reader)
end

---Sets the position, clamped to the table (like the replayer's byte array).
---@param position integer
function Reader:set(position)
  self.pos = math.max(0, math.min(self.length, position))
end

---@return integer
function Reader:available()
  return self.length - self.pos
end

---@param index integer
---@return integer
function Reader:at(index)
  if index < 0 or index >= self.length then
    return 0
  end
  return self.bytes[index] or 0
end

---@return integer
function Reader:u8()
  local value = self:at(self.pos)
  self.pos = self.pos + 1
  return value
end

---@return integer
function Reader:s8()
  local value = self:u8()
  return value > 127 and value - 256 or value
end

---@return integer
function Reader:u16()
  local high = self:u8()
  return high * 256 + self:u8()
end

---@return integer
function Reader:u32()
  local high = self:u16()
  return high * 65536 + self:u16()
end

---@param count integer
---@return string
function Reader:text(count)
  local chars = {}
  for _ = 1, math.min(count, self:available()) do
    chars[#chars + 1] = string.char(self:u8())
  end
  return table.concat(chars)
end

---Copies `count` bytes from the position into a new table of `size` bytes at `offset` (the rest stays 0).
---@param size integer
---@param offset integer
---@param count integer
---@return table<integer, integer> bytes
function Reader:copy(size, offset, count)
  local target = {}
  for index = 0, size - 1 do
    target[index] = 0
  end
  local finish = math.min(self.length, self.pos + count)
  for index = self.pos, finish - 1 do
    target[offset + index - self.pos] = self.bytes[index]
  end
  self.pos = math.max(self.pos, finish)
  return target
end

FcParser.Reader = Reader

---@class FcSample
---@field pointer integer 0-based start in `FcSong.memory`
---@field length integer bytes played once when the channel starts
---@field loop integer loop start relative to `pointer`
---@field repeat_length integer loop length in bytes (2 = no loop)
---@field loop_pointer integer
---@field index integer 0..9 samples, 10..89 synth waves, 100.. samples of the sample packs (FC 1.4)

---@class FcSong
---@field version integer VERSION_10 or VERSION_14
---@field sequence table<integer, integer> position lines of 13 bytes: per channel pattern, transpose, sound transpose,
---then the speed
---@field sequence_length integer
---@field position_count integer
---@field patterns table<integer, integer> 64 bytes per pattern (32 rows of note, info)
---@field patterns_length integer
---@field volume_sequences table<integer, integer> the instruments ("sounds"), 64 bytes each after the default sequence
---@field volume_sequences_length integer
---@field frequency_sequences table<integer, integer>
---@field frequency_sequences_length integer
---@field instrument_count integer number of volume sequences
---@field samples table<integer, FcSample>
---@field memory table<integer, integer> signed 8-bit sample memory, 0-based
---@field memory_length integer

---@param song FcSong
---@param bytes table<integer, integer>
---@param position integer
---@param length integer
---@return integer pointer
local function store(song, bytes, position, length)
  local pointer = song.memory_length
  for offset = 0, length - 1 do
    local value = bytes[position + offset] or 0
    song.memory[pointer + offset] = value > 127 and value - 256 or value
  end
  song.memory_length = pointer + math.max(0, length)
  return pointer
end

---@param song FcSong
---@param stream FcReader
---@param index integer
---@param sample_length integer
---@param loop integer
---@param repeat_length integer
---@param data_position integer
---@return integer stored bytes
local function add_sample(song, stream, index, sample_length, loop, repeat_length, data_position)
  local length = sample_length
  if loop + repeat_length > length then
    repeat_length = length - loop
  end
  if data_position + length > stream.length then
    length = stream.length - data_position
  end
  local pointer = store(song, stream.bytes, data_position, length)
  song.samples[index] = {
    pointer = pointer,
    length = length,
    loop = loop,
    repeat_length = repeat_length,
    loop_pointer = pointer + loop,
    index = index,
  }
  return length
end

---Whether the data starts with a Future Composer header.
---@param data string
---@return boolean
function FcParser.is_fc(data)
  local id = data:sub(1, 4)
  return id == 'SMOD' or id == 'FC14'
end

---Parses a Future Composer song.
---@param data string raw file contents
---@return FcSong|nil song
---@return string|nil error
function FcParser.parse(data)
  local bytes = {}
  for index = 1, #data do
    bytes[index - 1] = data:byte(index)
  end
  local stream = Reader.new(bytes, #data)
  local id = stream:text(4)
  local song = { samples = {}, memory = {}, memory_length = 0 }
  if id == 'SMOD' then
    song.version = FcParser.VERSION_10
  elseif id == 'FC14' then
    song.version = FcParser.VERSION_14
  else
    return nil, 'Not a Future Composer song (no SMOD or FC14 header).'
  end

  stream:set(4)
  local length = stream:u32()
  stream:set(song.version == FcParser.VERSION_10 and 100 or 180)
  song.sequence = stream:copy(length, 0, length)
  song.sequence_length = length
  song.position_count = math.floor(length / FcParser.SEQUENCE_LINE_SIZE)

  stream:set(12)
  length = stream:u32()
  stream:set(8)
  stream:set(stream:u32())
  song.patterns = stream:copy(length + 1, 0, length)
  song.patterns_length = length + 1

  -- Both sequence tables start with a default sequence (duration 1, end), as Flod writes it.
  local default_sequence = { 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, FcParser.SEQUENCE_END }
  stream:set(20)
  length = stream:u32()
  stream:set(16)
  stream:set(stream:u32())
  song.frequency_sequences = stream:copy(length + 9, FcParser.SEQUENCE_OFFSET, length)
  song.frequency_sequences_length = length + 9
  for index = 1, #default_sequence do
    song.frequency_sequences[index - 1] = default_sequence[index]
  end
  song.frequency_sequences[song.frequency_sequences_length - 1] = FcParser.SEQUENCE_END

  stream:set(28)
  length = stream:u32()
  stream:set(24)
  stream:set(stream:u32())
  song.volume_sequences = stream:copy(length + 8, FcParser.SEQUENCE_OFFSET, length)
  song.volume_sequences_length = length + 8
  for index = 1, #default_sequence do
    song.volume_sequences[index - 1] = default_sequence[index]
  end
  song.instrument_count = math.floor(length / 64)

  stream:set(32)
  local data_position = stream:u32()
  stream:set(40)
  local length_addition = song.version == FcParser.VERSION_10 and 0 or 2
  for index = 0, FcParser.SAMPLE_COUNT - 1 do
    local words = stream:u16()
    if words == 0 then
      stream:set(stream.pos + 4)
    else
      local sample_length = words * 2
      local header_position = stream.pos
      stream:set(data_position)
      if stream:text(4) == 'SSMP' then
        -- A sample pack (FC 1.4): up to ten samples after a header of 16 bytes each.
        local pack_offset = 0
        for pack_index = 0, FcParser.SAMPLE_COUNT - 1 do
          stream:set(stream.pos + 4)
          local pack_words = stream:u16()
          if pack_words > 0 then
            local loop = stream:u16()
            local repeat_length = stream:u16() * 2
            local sample_index = FcParser.PACK_SAMPLE_BASE + index * FcParser.SAMPLE_COUNT + pack_index
            add_sample(song, stream, sample_index, pack_words * 2 + 2, loop, repeat_length, data_position + pack_offset)
            pack_offset = pack_offset + pack_words * 2 + 2
            stream:set(stream.pos + 6)
          else
            stream:set(stream.pos + 10)
          end
        end
        data_position = data_position + sample_length + 2
        stream:set(header_position + 4)
      else
        stream:set(header_position)
        local loop = stream:u16()
        local repeat_length = stream:u16() * 2
        local stored =
          add_sample(song, stream, index, sample_length + length_addition, loop, repeat_length, data_position)
        data_position = data_position + stored
      end
    end
  end

  if song.version == FcParser.VERSION_10 then
    -- Built-in waves: their lengths in words first, then their samples (1-based Lua array).
    local wave_data = BUILT_IN_WAVE_COUNT + 1
    local wave_bytes = {}
    for index = 1, #Waves do
      wave_bytes[index - 1] = Waves[index] % 256
    end
    for index = 0, BUILT_IN_WAVE_COUNT - 1 do
      local wave_length = Waves[index + 1] * 2
      local pointer = store(song, wave_bytes, wave_data - 1, wave_length)
      wave_data = wave_data + wave_length
      song.samples[FcParser.WAVE_BASE + index] = {
        pointer = pointer,
        length = wave_length,
        loop = 0,
        repeat_length = wave_length,
        loop_pointer = pointer,
        index = FcParser.WAVE_BASE + index,
      }
    end
  else
    stream:set(36)
    local wave_position = stream:u32()
    stream:set(100)
    for index = FcParser.WAVE_BASE, WAVE_END - 1 do
      local wave_length = stream:u8() * 2
      if wave_length >= 2 then
        local stored_length = math.min(wave_length, stream.length - wave_position)
        local pointer = store(song, bytes, wave_position, stored_length)
        song.samples[index] = {
          pointer = pointer,
          length = stored_length,
          loop = 0,
          repeat_length = stored_length,
          loop_pointer = pointer,
          index = index,
        }
        wave_position = wave_position + stored_length
      end
    end
  end

  return song
end

---Reads and parses a file.
---@param file_name string
---@return FcSong|nil song
---@return string|nil error
function FcParser.parse_file(file_name)
  local file, open_error = io.open(file_name, 'rb')
  if not file then
    return nil, 'Cannot open file: ' .. tostring(open_error)
  end
  local data = file:read('*a')
  file:close()
  return FcParser.parse(data)
end

---Signed sample data of a range of the memory (1-based array).
---@param song FcSong
---@param pointer integer
---@param length integer
---@return number[]
function FcParser.sample_data(song, pointer, length)
  local result = {}
  for offset = 0, length - 1 do
    result[offset + 1] = song.memory[pointer + offset] or 0
  end
  return result
end

return FcParser
