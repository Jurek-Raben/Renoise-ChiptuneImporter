-- Frame simulator: plays one SoundMon instrument from note-on on a voice of the replayer, without patterns, and
-- records every frame: the wave as the channel plays it (synth instruments change it in place with envelope, effect
-- and modulation, so every frame's cycle is read from the memory), its volume (ADSR) and its period offset (LFO).
-- The loop the frames fall into is found by comparing the voice state and the wave.

local BpReplayer = require('bp.replayer')

local BpSimulator = {}

-- A phrase has at most 512 lines.
local MAX_FRAMES = 512

---@class BpFrame
---@field state string|nil 'sample' or the cycle's bytes; nil when the channel plays nothing
---@field cycle number[]|nil the cycle of a synth instrument (1-based)
---@field restart boolean the channel starts the sample in this frame
---@field volume integer 0..64, 0 when silent
---@field offset integer period offset from the note's table period

---@class BpSimulation
---@field frames BpFrame[]
---@field loop_start integer|nil
---@field loop_end integer|nil
---@field audible boolean

---Simulates an instrument.
---@param song BpSong
---@param instrument integer 1..15
---@return BpSimulation
function BpSimulator.run(song, instrument)
  local player = BpReplayer.new_player(song)
  local voice = player.voices[1]
  local channel = player.channels[1]
  local sample = song.samples[instrument] or song.samples[0]
  local note = BpReplayer.REFERENCE_NOTE
  local base_period = BpReplayer.period_of(note)
  -- The row asks for the instrument directly, also for instrument 0 (`sample` 0 would mean "keep the instrument").
  voice.sample = instrument
  local row = { note = note, sample = instrument, effect = 0, parameter = 0 }

  local function signature(state)
    return table.concat({
      state or '-',
      channel.enabled and 1 or 0,
      channel.period,
      channel.volume,
      voice.period,
      voice.volume,
      voice.adsr_control,
      voice.adsr_pointer,
      voice.adsr_counter,
      voice.lfo_control,
      voice.lfo_pointer,
      voice.lfo_counter,
      voice.eg_control,
      voice.eg_pointer,
      voice.eg_counter,
      voice.eg_value,
      voice.fx_control,
      voice.fx_counter,
      voice.mod_control,
      voice.mod_pointer,
      voice.mod_counter,
    }, ',')
  end

  local result = { frames = {}, audible = false }
  local seen = {}
  for frame = 1, MAX_FRAMES do
    player:process_frame(false, frame == 1 and row or nil)
    local state, cycle = nil, nil
    if sample.synth then
      local length = voice.sample_length
      if length >= 2 then
        cycle = {}
        for offset = 0, length - 1 do
          cycle[offset + 1] = player:mem(voice.sample_pointer + offset)
        end
        state = table.concat(cycle, ' ')
      end
    elseif sample.pointer >= 0 and sample.length > 0 then
      state = 'sample'
    end
    local volume = (state and channel.enabled) and channel.volume or 0
    result.audible = result.audible or volume > 0
    result.frames[frame] = {
      state = state,
      cycle = cycle,
      restart = channel.started,
      volume = volume,
      offset = channel.period - base_period,
    }
    local key = signature(state)
    local previous = seen[key]
    if previous then
      result.loop_start = previous + 1
      result.loop_end = frame
      break
    end
    seen[key] = frame
  end
  return result
end

return BpSimulator
