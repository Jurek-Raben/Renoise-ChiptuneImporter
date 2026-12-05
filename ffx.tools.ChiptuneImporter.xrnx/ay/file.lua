-- Reads AY chiptune files of the ZXAYEMUL format (Spectrum 128 / Amstrad CPC songs with their Z80 player code, the
-- format of Project AY and Game_Music_Emu): a port of ayFile.ts of the WaveTableImporter. The file holds memory blocks
-- to load, and per song the registers, stack, init and interrupt address the player starts with (see `AyRecorder`).
-- Pointers in the file are signed 16-bit big-endian offsets from the pointer's own position. Offsets here are 0-based
-- like the file format's.

local AyFile = {}

local FILE_MARK = 'ZXAYEMUL'
-- Offsets of the file header.
local HEADER_AUTHOR = 12
local HEADER_MISCELLANEOUS = 14
local HEADER_SONG_COUNT = 16
local HEADER_FIRST_SONG = 17
local HEADER_SONGS = 18
local SONG_ENTRY_BYTES = 4
-- Offsets of a song's data.
local SONG_LENGTH = 4
local SONG_FADE_LENGTH = 6
local SONG_HIGH_REGISTER = 8
local SONG_LOW_REGISTER = 9
local SONG_POINTS = 10
local SONG_ADDRESSES = 12
-- Offsets of the points: stack, init and interrupt address.
local POINTS_STACK = 0
local POINTS_INIT = 2
local POINTS_INTERRUPT = 4
local ADDRESS_ENTRY_BYTES = 6
local MEMORY_SIZE = 0x10000

---@class AyMemoryBlock
---@field address integer
---@field offset integer 0-based offset of the bytes in the file
---@field length integer

---@class AySongEntry
---@field name string
---@field length_frames integer length in frames (1/50 s); 0 = not known
---@field fade_frames integer
---@field high_register integer the player starts with A, B, D, H (and IX/IY high bytes) set to this ...
---@field low_register integer ... and F, C, E, L (and the low bytes) to this
---@field stack integer
---@field init_address integer 0 = the address of the first block
---@field interrupt_address integer 0 = the init routine sets up its own interrupt (IM 2)
---@field blocks AyMemoryBlock[]

---@class AyFileData
---@field data string the file
---@field author string
---@field miscellaneous string
---@field first_song integer 0-based
---@field songs AySongEntry[]

---Whether the data is a ZXAYEMUL file.
---@param data string
---@return boolean
function AyFile.is_ay(data)
  return #data > HEADER_SONGS + 2 and data:sub(1, #FILE_MARK) == FILE_MARK
end

---Parses an AY file.
---@param data string
---@return AyFileData|nil file
---@return string|nil error
function AyFile.parse(data)
  if not AyFile.is_ay(data) then
    return nil, 'Not a ZXAYEMUL file'
  end
  local function byte(offset)
    return data:byte(offset + 1) or 0
  end
  local function word(offset)
    if offset < 0 or offset + 1 >= #data then
      error(('AY file ends before offset %d'):format(offset), 0)
    end
    return byte(offset) * 256 + byte(offset + 1)
  end
  -- The target of the relative pointer at `offset`, or nil for a null pointer.
  local function pointer(offset)
    local value = word(offset)
    if value == 0 then
      return nil
    end
    return offset + (value >= 0x8000 and value - 0x10000 or value)
  end
  local function text(offset)
    if not offset or offset < 0 or offset >= #data then
      return ''
    end
    local finish = data:find('%z', offset + 1) or (#data + 1)
    return (data:sub(offset + 1, finish - 1):gsub('^%s+', ''):gsub('%s+$', ''))
  end

  local ok, result = pcall(function()
    local song_count = byte(HEADER_SONG_COUNT) + 1
    local songs_offset = pointer(HEADER_SONGS)
    if not songs_offset then
      error('AY file has no songs', 0)
    end
    local songs = {}
    for index = 0, song_count - 1 do
      local entry = songs_offset + index * SONG_ENTRY_BYTES
      local song_data = pointer(entry + 2)
      if not song_data then
        error(('AY song %d has no data'):format(index + 1), 0)
      end
      local points = pointer(song_data + SONG_POINTS)
      local addresses = pointer(song_data + SONG_ADDRESSES)
      local blocks = {}
      if addresses then
        local block = addresses
        while word(block) ~= 0 do
          local address = word(block)
          local source = pointer(block + 4)
          if source then
            -- Blocks are clipped to the end of the file and of the memory (as Game_Music_Emu does).
            local length = math.min(word(block + 2), #data - source, MEMORY_SIZE - address)
            if length > 0 then
              blocks[#blocks + 1] = { address = address, offset = source, length = length }
            end
          end
          block = block + ADDRESS_ENTRY_BYTES
        end
      end
      songs[#songs + 1] = {
        name = text(pointer(entry)),
        length_frames = word(song_data + SONG_LENGTH),
        fade_frames = word(song_data + SONG_FADE_LENGTH),
        high_register = byte(song_data + SONG_HIGH_REGISTER),
        low_register = byte(song_data + SONG_LOW_REGISTER),
        stack = points and word(points + POINTS_STACK) or 0,
        init_address = points and word(points + POINTS_INIT) or 0,
        interrupt_address = points and word(points + POINTS_INTERRUPT) or 0,
        blocks = blocks,
      }
    end
    return {
      data = data,
      author = text(pointer(HEADER_AUTHOR)),
      miscellaneous = text(pointer(HEADER_MISCELLANEOUS)),
      first_song = byte(HEADER_FIRST_SONG),
      songs = songs,
    }
  end)
  if not ok then
    return nil, tostring(result)
  end
  return result
end

return AyFile
