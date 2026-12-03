-- Frame simulator: plays one Delta Music 2 instrument from note-on on a voice of the replayer, without patterns, and
-- records every frame: the wave (or the sample) the channel plays, its volume and the instrument's own period offset
-- (vibrato table and the instrument's pitch bend). The pattern's part of the pitch (note, arpeggio, portamento, pitch
-- bend effects) is recorded per trigger by `Dm2Scan`. The loop the frames fall into is found by comparing the voice
-- state.

local bit = require('bit')

local Dm2Replayer = require('dm2.replayer')

local Dm2Simulator = {}

-- A phrase has at most 512 lines.
local MAX_FRAMES = 512
-- Any note: the recorded part does not depend on it (period 428).
local REFERENCE_NOTE = 49
-- Noise of the replayer (wave 0): 64 bytes per frame from a 32-bit generator.
local NOISE_ROTATION = 7
local NOISE_ADDITION = 0x6eca756d
local NOISE_MASK = 0x9e59a92b
local NOISE_FRAMES = 64

---@class Dm2Frame
---@field state string|nil 'sample', 'noise' or 'wave:<number>:<length>'; nil when the channel plays nothing
---@field wave integer|nil wave number (synth instruments)
---@field length integer|nil bytes of the wave the channel plays
---@field restart boolean the channel starts the sample in this frame
---@field volume integer 0..63, 0 when silent
---@field vibrato integer period offset of the vibrato table and the instrument's pitch bend

---@class Dm2Simulation
---@field frames Dm2Frame[]
---@field loop_start integer|nil
---@field loop_end integer|nil
---@field audible boolean

---Simulates an instrument.
---@param song Dm2Song
---@param instrument integer 0-based
---@return Dm2Simulation
function Dm2Simulator.run(song, instrument)
  local player = Dm2Replayer.new_player(song)
  for index, voice in ipairs(player.voices) do
    voice.track_length = index == 1 and 1 or 0
  end
  local voice = player.voices[1]
  local channel = player.channels[1]
  voice.step = { pattern = 0, transpose = 0 }
  player:trigger_note(1, REFERENCE_NOTE, instrument)
  local sampled = voice.sample.synth < 0

  local function signature()
    return table.concat({
      channel.pointer,
      channel.length,
      channel.enabled and 1 or 0,
      voice.table_counter,
      voice.table_position,
      voice.vibrato_counter,
      voice.vibrato_direction,
      voice.vibrato_position,
      voice.vibrato_period,
      voice.vibrato_sustain,
      voice.volume,
      voice.volume_position,
      voice.volume_sustain,
    }, ',')
  end

  local result = { frames = {}, audible = false }
  local seen = {}
  for frame = 1, MAX_FRAMES do
    player:process_frame(false)
    local state, wave, length = nil, nil, nil
    if sampled then
      if voice.sample.length > 0 then
        state = 'sample'
      end
    elseif channel.length >= 2 then
      wave = math.floor(channel.pointer / 256)
      length = channel.length
      -- The replayer overwrites the first bytes of the wave memory with noise every frame: wave 0 plays noise.
      state = wave == 0 and 'noise' or ('wave:%d:%d'):format(wave, length)
    end
    local audible = state ~= nil and channel.enabled
    local volume = audible and channel.volume or 0
    result.audible = result.audible or volume > 0
    result.frames[frame] = {
      state = state,
      wave = wave,
      length = length,
      restart = channel.started,
      volume = volume,
      vibrato = voice.vibrato_period,
    }
    local key = signature()
    local previous = seen[key]
    if previous then
      -- The state after this frame equals the state after `previous`: frames previous+1 .. frame repeat forever.
      result.loop_start = previous + 1
      result.loop_end = frame
      break
    end
    seen[key] = frame
  end
  return result
end

---Noise as the replayer makes it, for the noise sample: 64 frames of 64 bytes (signed 8-bit, 1-based).
---@return number[]
function Dm2Simulator.noise_buffer()
  local buffer = {}
  local state = 0
  for _ = 1, NOISE_FRAMES do
    for _ = 1, Dm2Replayer.NOISE_LENGTH / 4 do
      state = bit.rol(state, NOISE_ROTATION)
      state = bit.bxor(bit.tobit(state + NOISE_ADDITION), NOISE_MASK)
      for shift = 24, 0, -8 do
        local value = bit.band(bit.rshift(state, shift), 255)
        buffer[#buffer + 1] = value > 127 and value - 256 or value
      end
    end
  end
  return buffer
end

return Dm2Simulator
