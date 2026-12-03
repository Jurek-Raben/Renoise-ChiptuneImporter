-- Frame simulator: plays one Future Composer instrument ("sound": a volume sequence with the frequency sequence it
-- starts) from note-on, frame by frame, without audio. Port of `triggerNote` and `processVoice` of the replayer
-- (WaveTableImporter src/shared/fc/fcReplayer.ts, after Flod JS 2.1).
--
-- Not part of it: the note (the frames keep the frequency sequence transpose, the phrase builder adds the note) and
-- the pattern portamento (baked per trigger, see `FcPatternConverter`). The vibrato is simulated without the note's
-- octave scaling (the phrase builder applies it); it is either baked into the phrases or played as pattern vibrato
-- 0Vxy (see `FcInstrumentWriter`). The result describes every frame (one phrase line each) and the loop the frames
-- fall into, found by comparing the voice state (with the vibrato only when it is baked).

local FcParser = require('fc.parser')

local FcSimulator = {}

-- A phrase has at most 512 lines.
local MAX_FRAMES = 512

-- Guard against sequences that jump to themselves without a step in between (the replayer would hang).
local MAX_COMMANDS_PER_FRAME = 64

local SEQUENCE_END = FcParser.SEQUENCE_END
local SEQUENCE_OFFSET = FcParser.SEQUENCE_OFFSET

---@class FcFrame
---@field sample integer|nil sample index of the playing wave or sample (nil before the first one)
---@field restart boolean the channel (re)starts the sample in this frame (E2 / E9: Paula plays it from the start)
---@field volume integer 0..64, 0 when silent
---@field transpose integer frequency sequence value: added to the note, or a fixed note when negative
---@field bend integer period offset of the pitch bends (EA)
---@field vibrato_speed integer
---@field vibrato_depth integer
---@field vibrato_offset integer period offset of the vibrato before the octave scaling (`FcTables.vibrato_shift`)

---@class FcSimulation
---@field frames FcFrame[] 1-based, frame 1 = the frame of the note-on
---@field loop_start integer|nil 1-based first frame of the loop
---@field loop_end integer|nil 1-based last frame of the loop
---@field vibrato_delay integer frames before the vibrato starts
---@field transposes integer[] distinct non-negative transposes of the frames (sorted)
---@field audible boolean some frame plays a sample
---@field has_vibrato boolean some frame has a vibrato offset
---@field with_vibrato FcSimulation|nil the same sound simulated with the vibrato in the loop detection (set by the
---caller's cache)

---@class FcSimulationOptions
---@field vibrato boolean|nil the loop includes the vibrato (for phrases with baked vibrato)

---@param voice table
local function volume_bend(voice)
  voice.volume_bend_flag = 1 - voice.volume_bend_flag
  if voice.volume_bend_flag == 1 then
    voice.volume_bend_time = voice.volume_bend_time - 1
    voice.volume = voice.volume + voice.volume_bend_speed
    if voice.volume < 0 or voice.volume > 64 then
      voice.volume_bend_time = 0
    end
  end
end

---Simulates a sound.
---@param song FcSong
---@param sound integer 0-based volume sequence number
---@param options FcSimulationOptions|nil
---@return FcSimulation
function FcSimulator.run(song, sound, options)
  local with_vibrato = options ~= nil and options.vibrato == true
  local Reader = FcParser.Reader
  local frequency_sequences = Reader.new(song.frequency_sequences, song.frequency_sequences_length)
  local volume_sequences = Reader.new(song.volume_sequences, song.volume_sequences_length)

  -- Voice and channel after `triggerNote` on a fresh voice.
  local voice = {
    sample = nil,
    enabled = false,
    frequency_step = 0,
    frequency_position = 0,
    frequency_sustain = 0,
    frequency_transpose = 0,
    volume_step = 0,
    volume_position = 0,
    volume_counter = 1,
    volume_speed = 1,
    volume_sustain = 0,
    pitch = 0,
    volume = 0,
    pitch_bend_flag = 0,
    pitch_bend_speed = 0,
    pitch_bend_time = 0,
    volume_bend_flag = 0,
    volume_bend_speed = 0,
    volume_bend_time = 0,
    vibrato_speed = 0,
    vibrato_depth = 0,
    vibrato_delay = 0,
    vibrato = 0,
    vibrato_flag = 0,
  }
  local channel_enabled = false

  local position = SEQUENCE_OFFSET + sound * 64
  volume_sequences:set(0)
  if position >= 0 and position < volume_sequences.length then
    volume_sequences:set(position)
  end
  voice.volume_speed = volume_sequences:u8()
  voice.volume_counter = voice.volume_speed
  voice.frequency_position = SEQUENCE_OFFSET + volume_sequences:u8() * 64
  voice.vibrato_speed = volume_sequences:u8()
  voice.vibrato_depth = volume_sequences:u8()
  voice.vibrato = voice.vibrato_depth
  voice.vibrato_delay = volume_sequences:u8()
  voice.volume_position = volume_sequences.pos

  ---The frequency sequence part of `processVoice`.
  local function process_frequency()
    local commands = 0
    local loop_sustain
    repeat
      loop_sustain = false
      if voice.frequency_sustain ~= 0 then
        voice.frequency_sustain = voice.frequency_sustain - 1
        break
      end
      frequency_sequences:set(voice.frequency_position + voice.frequency_step)
      local loop_effect
      repeat
        loop_effect = false
        commands = commands + 1
        if commands > MAX_COMMANDS_PER_FRAME or frequency_sequences:available() <= 0 then
          break
        end
        local info = frequency_sequences:u8()
        if info == SEQUENCE_END then
          break
        end
        if info == 0xe0 then
          voice.frequency_step = frequency_sequences:u8() % 64
          frequency_sequences:set(voice.frequency_position + voice.frequency_step)
          info = frequency_sequences:u8()
        end
        if info == 0xe2 or info == 0xe4 then
          -- E2 sets the wave and restarts the volume sequence, E4 only changes the wave.
          if info == 0xe2 then
            channel_enabled = false
            voice.enabled = true
            voice.volume_counter = 1
            voice.volume_step = 0
          end
          local sample = song.samples[frequency_sequences:u8()]
          if not sample then
            voice.enabled = false
          end
          voice.sample = sample
          voice.frequency_step = voice.frequency_step + 2
        elseif info == 0xe9 then
          -- Sample of a sample pack.
          local base = FcParser.PACK_SAMPLE_BASE + frequency_sequences:u8() * FcParser.SAMPLE_COUNT
          local sample = song.samples[base + frequency_sequences:u8()]
          if sample then
            channel_enabled = false
            voice.enabled = true
          end
          voice.sample = sample
          voice.volume_counter = 1
          voice.volume_step = 0
          voice.frequency_step = voice.frequency_step + 3
        elseif info == 0xe7 then
          -- Continue with another frequency sequence.
          loop_effect = true
          voice.frequency_position = SEQUENCE_OFFSET + frequency_sequences:u8() * 64
          if voice.frequency_position >= frequency_sequences.length then
            voice.frequency_position = 0
          end
          voice.frequency_step = 0
          frequency_sequences:set(voice.frequency_position)
        elseif info == 0xea then
          voice.pitch_bend_speed = frequency_sequences:s8()
          voice.pitch_bend_time = frequency_sequences:u8()
          voice.frequency_step = voice.frequency_step + 3
        elseif info == 0xe8 then
          loop_sustain = true
          voice.frequency_sustain = frequency_sequences:u8()
          voice.frequency_step = voice.frequency_step + 2
        elseif info == 0xe3 then
          voice.vibrato_speed = frequency_sequences:u8()
          voice.vibrato_depth = frequency_sequences:u8()
          voice.frequency_step = voice.frequency_step + 3
        end
        if not loop_sustain and not loop_effect then
          frequency_sequences:set(voice.frequency_position + voice.frequency_step)
          voice.frequency_transpose = frequency_sequences:s8()
          voice.frequency_step = voice.frequency_step + 1
        end
      until not loop_effect
    until not loop_sustain or commands > MAX_COMMANDS_PER_FRAME
  end

  ---The volume sequence part of `processVoice`.
  local function process_volume()
    if voice.volume_sustain ~= 0 then
      voice.volume_sustain = voice.volume_sustain - 1
    elseif voice.volume_bend_time ~= 0 then
      volume_bend(voice)
    else
      voice.volume_counter = voice.volume_counter - 1
      if voice.volume_counter == 0 then
        voice.volume_counter = voice.volume_speed
        local commands = 0
        local loop_effect
        repeat
          loop_effect = false
          commands = commands + 1
          volume_sequences:set(voice.volume_position + voice.volume_step)
          if commands > MAX_COMMANDS_PER_FRAME or volume_sequences:available() <= 0 then
            break
          end
          local info = volume_sequences:u8()
          if info == SEQUENCE_END then
            break
          end
          if info == 0xea then
            voice.volume_bend_speed = volume_sequences:s8()
            voice.volume_bend_time = volume_sequences:u8()
            voice.volume_step = voice.volume_step + 3
            volume_bend(voice)
          elseif info == 0xe8 then
            voice.volume_sustain = volume_sequences:u8()
            voice.volume_step = voice.volume_step + 2
          elseif info == 0xe0 then
            loop_effect = true
            voice.volume_step = volume_sequences:u8() % 64 - 5
          else
            voice.volume = info
            voice.volume_step = voice.volume_step + 1
          end
        until not loop_effect
      end
    end
  end

  ---True when the volume sequence has ended (its counter no longer changes anything).
  ---@return boolean
  local function volume_ended()
    local index = voice.volume_position + voice.volume_step
    return index >= volume_sequences.length or volume_sequences:at(index) == SEQUENCE_END
  end

  ---The vibrato part of `processVoice`: the period offset before the octave scaling (0 during the delay).
  ---@return integer
  local function process_vibrato()
    if voice.vibrato_delay ~= 0 then
      voice.vibrato_delay = voice.vibrato_delay - 1
      return 0
    end
    local value = voice.vibrato
    if voice.vibrato_flag == 1 then
      local delta = voice.vibrato_depth * 2
      value = value + voice.vibrato_speed
      if value > delta then
        value = delta
        voice.vibrato_flag = 0
      end
    else
      value = value - voice.vibrato_speed
      if value < 0 then
        value = 0
        voice.vibrato_flag = 1
      end
    end
    voice.vibrato = value
    return value - voice.vibrato_depth
  end

  ---Key of everything that decides the following frames. The vibrato only counts when it is baked; without speed or
  ---depth it changes nothing.
  ---@return string
  local function signature()
    local idle_volume = voice.volume_sustain == 0 and voice.volume_bend_time == 0 and volume_ended()
    local vibrato = '-'
    if with_vibrato then
      local running = voice.vibrato_speed ~= 0 and voice.vibrato_depth ~= 0
      vibrato = table.concat({
        voice.vibrato_delay,
        running and voice.vibrato or '-',
        running and voice.vibrato_flag or '-',
      }, '/')
    end
    return table.concat({
      vibrato,
      voice.sample and voice.sample.index or -1,
      voice.enabled and 1 or 0,
      channel_enabled and 1 or 0,
      voice.frequency_position,
      voice.frequency_step,
      voice.frequency_sustain,
      voice.frequency_transpose,
      voice.volume_step,
      idle_volume and '-' or voice.volume_counter,
      voice.volume_sustain,
      voice.volume,
      voice.pitch,
      voice.pitch_bend_time ~= 0 and voice.pitch_bend_flag or '-',
      voice.pitch_bend_speed,
      voice.pitch_bend_time,
      voice.volume_bend_time ~= 0 and voice.volume_bend_flag or '-',
      voice.volume_bend_speed,
      voice.volume_bend_time,
      voice.vibrato_speed,
      voice.vibrato_depth,
    }, ',')
  end

  local result = {
    frames = {},
    vibrato_delay = voice.vibrato_delay,
    transposes = {},
    audible = false,
    has_vibrato = false,
  }
  local seen, transposes = {}, {}

  for frame = 1, MAX_FRAMES do
    process_frequency()
    process_volume()
    local vibrato_offset = process_vibrato()
    result.has_vibrato = result.has_vibrato or vibrato_offset ~= 0
    -- Pitch bend every second frame (the flag runs freely in the replayer; here it starts with the note).
    -- ASSUMPTION: the bend starts on the first frame; in the song it may start one frame later.
    voice.pitch_bend_flag = 1 - voice.pitch_bend_flag
    if voice.pitch_bend_flag == 1 and voice.pitch_bend_time ~= 0 then
      voice.pitch_bend_time = voice.pitch_bend_time - 1
      voice.pitch = voice.pitch - voice.pitch_bend_speed
    end

    local restart = false
    if voice.sample then
      restart = not channel_enabled and voice.enabled
      channel_enabled = voice.enabled
    end
    local audible = voice.sample ~= nil and channel_enabled and voice.sample.length > 0
    result.audible = result.audible or (audible and voice.volume > 0)
    result.frames[frame] = {
      sample = voice.sample and voice.sample.index or nil,
      restart = restart,
      volume = audible and math.max(0, math.min(64, voice.volume)) or 0,
      transpose = voice.frequency_transpose,
      bend = voice.pitch,
      vibrato_speed = voice.vibrato_speed,
      vibrato_depth = voice.vibrato_depth,
      vibrato_offset = vibrato_offset,
    }
    if voice.frequency_transpose >= 0 and not transposes[voice.frequency_transpose] then
      transposes[voice.frequency_transpose] = true
      result.transposes[#result.transposes + 1] = voice.frequency_transpose
    end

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
  table.sort(result.transposes)

  return result
end

---Frame of the simulation at a frame count since the note-on (beyond the simulated frames, inside the loop).
---@param simulation FcSimulation
---@param frame integer 1-based
---@return FcFrame
function FcSimulator.frame_at(simulation, frame)
  local count = #simulation.frames
  if frame <= count then
    return simulation.frames[math.max(1, frame)]
  end
  if simulation.loop_start then
    local loop_length = simulation.loop_end - simulation.loop_start + 1
    return simulation.frames[simulation.loop_start + (frame - simulation.loop_start) % loop_length]
  end
  return simulation.frames[count]
end

return FcSimulator
