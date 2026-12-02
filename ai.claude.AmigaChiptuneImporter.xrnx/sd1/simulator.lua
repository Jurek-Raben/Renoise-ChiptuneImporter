-- Frame simulator: plays one SidMon 1 instrument from note-on on a voice of the replayer, without patterns, and records
-- every frame: the wave as the channel plays it (wave list; the song's two wave mixers run from the song start, so a
-- note of the song may meet them at another phase), the volume (envelope), and what the period consists of (the
-- instrument's arpeggio step and its pitch fall and phase shift on top). The loop is found by comparing the state.

local Sd1Replayer = require('sd1.replayer')

local Sd1Simulator = {}

-- A phrase has at most 512 lines.
local MAX_FRAMES = 512

---@class Sd1Frame
---@field state string|nil 'sample' or the wave's bytes
---@field cycle number[]|nil the wave of a synth instrument (1-based)
---@field restart boolean
---@field volume integer 0..64
---@field arpeggio integer the instrument's arpeggio step (added to the note's table index)
---@field extra integer period added to the table period (pitch fall, phase shift)

---@class Sd1Simulation
---@field frames Sd1Frame[]
---@field loop_start integer|nil
---@field loop_end integer|nil
---@field audible boolean
---@field finetune integer table offset of the instrument

---Simulates an instrument.
---@param song Sd1Song
---@param instrument integer
---@return Sd1Simulation
function Sd1Simulator.run(song, instrument)
  local player = Sd1Replayer.new_player(song)
  local voice = player.voices[1]
  local channel = player.channels[1]
  voice.sample = instrument
  local sample = player:sample_of(instrument)
  local sampled = sample.waveform >= Sd1Replayer.FIRST_SAMPLE_WAVEFORM
  local note = song.reference_note
  local row = { note = note, sample = instrument, effect = 0, parameter = 0, speed = 0 }

  local result = { frames = {}, audible = false, finetune = sample.finetune }
  local seen = {}
  for frame = 1, MAX_FRAMES do
    player:process_frame(false, frame == 1 and row or nil)
    local state, cycle = nil, nil
    if sampled then
      if sample.length > 0 then
        state = 'sample'
      end
    elseif channel.length >= 2 then
      cycle = {}
      for offset = 0, channel.length - 1 do
        cycle[offset + 1] = player:mem(channel.pointer + offset)
      end
      state = table.concat(cycle, ' ')
    end
    local arpeggio = sample.arpeggio[voice.arpeggio_counter] or 0
    local table_pitch = Sd1Replayer.table_period(sample.finetune + arpeggio + voice.note)
    local volume = state and channel.volume or 0
    result.audible = result.audible or volume > 0
    result.frames[frame] = {
      state = state,
      cycle = cycle,
      restart = channel.started,
      volume = volume,
      arpeggio = arpeggio,
      extra = voice.period - table_pitch,
    }
    local key = table.concat({
      state or '-',
      channel.pointer,
      channel.length,
      channel.volume,
      voice.volume,
      voice.envelope_counter,
      voice.sustain_counter,
      voice.arpeggio_counter,
      voice.phase_timer,
      voice.phase_speed,
      voice.pitch_fall_counter,
      voice.wave_position,
      voice.wave_timer,
      voice.wait_counter,
    }, ',')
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

return Sd1Simulator
