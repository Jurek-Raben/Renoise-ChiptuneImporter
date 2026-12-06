-- Builds neutral phrase data (no Renoise API) from a simulated note, for one triggered note: one line per frame with
-- the sample of the frame's waveform state, the absolute pitch and the envelope volume. Only changes are written.
--
-- AHX keeps the playback position when the waveform changes; Renoise restarts a sample on every trigger. To keep the
-- phase, the builder follows the playback position of the cycle (from the pitch of every frame) and starts each
-- switched sample at that position with a sample offset (0Sxx). This depends on the pitch, so there is one phrase per
-- triggered note.
--
-- Pitch: the exact pitch comes from the AHX period (performance note + performance portamento, plus the track
-- portamento for variant phrases with a baked slide, see `Portamento`). The phrase note column only has
-- semitones, so the rest is carried by the sample: every sample is a waveform state with a fine tune (`fine_steps`
-- per semitone). A line addresses its sample by `state_index` and `fine_index`; the instrument writer turns these
-- pairs into sample indices.

local NoteUsage = require('ahx.note_usage')
local Tables = require('ahx.tables')
local Waves = require('ahx.waves')

local PhraseBuilder = {}

-- Phrases have at most 512 lines.
local MAX_LINES = 512

-- Base note of the samples, see `SampleWriter`.
local BASE_NOTE = 48

-- Pitch change from one frame to the next that counts as a jump (arpeggio) instead of a slide step.
local JUMP_SEMITONES = 0.5

local MIN_PERIOD = 0x0071
local MAX_PERIOD = 0x0d60

---@class AhxPhraseLine
---@field note integer|nil
---@field instrument integer|nil 0-based sample index (set by the instrument writer from the sample key)
---@field sample_key string|nil `state_index .. ':' .. fine_index`
---@field state_index integer|nil waveform state
---@field fine_index integer|nil fine tune in 1/fine_steps semitones
---@field volume integer|nil 0..0x80
---@field glide boolean|nil pitch change of the playing sample without retrigger
---@field note_off boolean|nil
---@field offset integer|nil sample offset 0..255 (frame of the 256-frame buffer)

---@class AhxPhraseData
---@field note integer the triggering Renoise note
---@field number_of_lines integer
---@field lines table<integer, AhxPhraseLine>
---@field loop_start integer|nil
---@field loop_end integer|nil
---@field transpose { base_note: integer, up: integer }|nil played transposed by the pattern note (SID/AY, set by
---`SidWriter`): key tracking relative to `base_note`, at most `up` semitones higher

---@param value number
---@param low number
---@param high number
---@return number
local function clamp(value, low, high)
  return math.max(low, math.min(high, value))
end

-- AHX C-3 (period 856) is Renoise C-3 (note 36), see `SampleWriter`.
local REFERENCE_PERIOD = 856
local REFERENCE_NOTE = 36

---Exact Renoise pitch (fractional note) of an AHX note plus a period offset, clamped like the replayer.
---@param ahx_note integer
---@param period_offset integer
---@param tempered boolean the note sits exactly on its Renoise note, a period offset (slide) is relative to that
---@return number
local function exact_pitch(ahx_note, period_offset, tempered)
  local note = clamp(ahx_note, 0, 60)
  local note_period = Tables.PERIODS[note]
  local period = clamp(note_period + period_offset, MIN_PERIOD, MAX_PERIOD)
  if tempered and note_period > 0 then
    return note + NoteUsage.NOTE_OFFSET + 12 * math.log(note_period / period) / math.log(2)
  end
  return REFERENCE_NOTE + 12 * math.log(REFERENCE_PERIOD / period) / math.log(2)
end

---Frames of the simulation; a loop longer than one frame is unrolled up to the phrase length, so the phase stays
---right for as long as possible (only the repeats of the last loop pass can drift).
---A one-frame loop is a steady state. A phrase must keep running to keep its volume (after a one-shot phrase ends, the
---sample plays on at the pattern volume), so a silent steady state ends with a note-off and an audible one becomes a
---two-line loop (Renoise needs loop end > loop start). A baked slide must not run inside the loop: the steady state is
---repeated until `min_length` frames (the slide's length) before it loops.
---@param simulation AhxSimulation
---@param min_length integer frames before an audible steady state may loop
---@return AhxFrame[] frames
---@return integer|nil loop_start
---@return integer|nil loop_end
---@return boolean note_off end the phrase with a note-off line after the frames
local function unrolled_frames(simulation, min_length)
  local frames = {}
  for index, frame in ipairs(simulation.frames) do
    frames[index] = frame
  end

  local loop_start, loop_end = simulation.loop_start, simulation.loop_end
  if not loop_start then
    return frames, nil, nil, false
  end
  if loop_end <= loop_start then
    local last = frames[#frames]
    if last.volume == 0 then
      return frames, nil, nil, true
    end
    while #frames < math.min(min_length, MAX_LINES - 1) do
      frames[#frames + 1] = last
    end
    frames[#frames + 1] = last
    return frames, #frames - 1, #frames, false
  end

  local length = loop_end - loop_start + 1
  local first = loop_start
  while #frames + length <= MAX_LINES do
    first = #frames + 1
    for index = loop_start, loop_end do
      frames[#frames + 1] = frames[index]
    end
  end
  return frames, first, #frames, false
end

-- Shared with the Future Composer phrases.
PhraseBuilder.unroll = unrolled_frames

---Index of the simulated frame an unrolled frame repeats.
---@param simulation { frames: table, loop_start: integer|nil, loop_end: integer|nil }
---@param index integer 1-based unrolled frame
---@return integer
function PhraseBuilder.simulated_index(simulation, index)
  if index <= #simulation.frames then
    return index
  end
  local loop_length = simulation.loop_end - simulation.loop_start + 1
  return simulation.loop_start + (index - simulation.loop_start) % loop_length
end

---@class PhraseFrames
---@field trigger_note integer Renoise note the phrase plays
---@field pitches number[] exact Renoise pitch (fractional note, 0..119) per frame
---@field states integer[] sample state per frame
---@field volumes integer[] 0..0x80 per frame
---@field retriggers boolean[]|nil the frame restarts its sample from the beginning
---@field loop_start integer|nil
---@field loop_end integer|nil
---@field note_off boolean end the phrase with a note-off line after the frames
---@field fine_steps integer fine tune steps per semitone (1 = semitones only)
---@field sample_rate number rate of the samples at their base note (`Tables.TUNINGS`)
---@field frames_per_second number
---@field buffer_length fun(state: integer): integer frames of the sample of a state (the phase runs through them)
---@field continuous fun(previous: integer, state: integer): boolean a switch to `state` keeps the playback position
---@field cycle_length (fun(state: integer): integer)|nil cycle of a state: a continuous switch keeps the phase in the
---cycle (default: the position in the buffer stays)
---@field glide_only (fun(state: integer): boolean)|nil pitch changes of the state never switch its sample

---Builds the phrase lines of a note from its frames (format independent): one line per frame, only changes written.
---A line addresses its sample by `state_index` and `fine_index`; the instrument writer turns these pairs into sample
---indices.
---@param input PhraseFrames
---@return AhxPhraseData
function PhraseBuilder.from_frames(input)
  local pitches, states, volumes = input.pitches, input.states, input.volumes
  local retriggers = input.retriggers or {}
  local fine_steps = input.fine_steps
  local glide_only = input.glide_only or function()
    return false
  end
  local count = #pitches
  local loop_start, loop_end = input.loop_start, input.loop_end
  local data = {
    note = input.trigger_note,
    number_of_lines = input.note_off and count + 1 or count,
    lines = {},
    loop_start = loop_start,
    loop_end = loop_end,
  }

  -- Renoise note, fine tune, sample key and played pitch of every frame.
  local notes, fines, samples, played = {}, {}, {}, {}
  -- Pitch jumps (arpeggios) keep the playing sample: a jump of at least JUMP_SEMITONES with an unchanged waveform state
  -- only changes the note (0GFF) and keeps the fine tune of the playing sample (off by a few cents of the period
  -- table tuning), until the waveform state changes or the pitch moves in small steps (slide). Otherwise every
  -- arpeggio step would be a sample switch, which the PWM crossfade smeared and dipped (xeron - 64k is all you need,
  -- AHX 1 / instrument 02).
  local previous_pitch, sticky_fine = nil, nil
  for index = 1, count do
    local pitch = math.floor(pitches[index] * fine_steps + 0.5) / fine_steps
    local state = states[index]
    if index > 1 then
      local jump = math.abs(pitch - previous_pitch)
      if state ~= states[index - 1] or retriggers[index] then
        sticky_fine = nil
      elseif glide_only(state) then
        sticky_fine = fines[index - 1]
      elseif jump > 0 and jump < JUMP_SEMITONES then
        sticky_fine = nil
      elseif jump >= JUMP_SEMITONES then
        sticky_fine = fines[index - 1]
      end
    end
    previous_pitch = pitch

    local note, fine
    if sticky_fine then
      fine = sticky_fine
      note = math.floor(pitch - fine / fine_steps + 0.5)
    else
      note = math.floor(pitch + 0.5)
      fine = math.floor((pitch - note) * fine_steps + 0.5)
    end
    notes[index] = note
    fines[index] = fine
    played[index] = note + fine / fine_steps
    samples[index] = state .. ':' .. fine
  end

  -- Playback position inside the sample buffer (frames), as Renoise plays it.
  local position = 0
  for index = 1, count do
    -- Lines are written as changes. The loop start can be reached from the line before it and from the loop end.
    local previous = { index - 1 }
    if index == loop_start then
      previous[#previous + 1] = loop_end
    end

    local note_changed, sample_changed, volume_changed = index == 1, index == 1, index == 1
    for _, other in ipairs(previous) do
      if other >= 1 then
        note_changed = note_changed or notes[other] ~= notes[index]
        sample_changed = sample_changed or samples[other] ~= samples[index]
        volume_changed = volume_changed or volumes[other] ~= volumes[index]
      end
    end
    sample_changed = sample_changed or retriggers[index] == true

    local line = {}
    if note_changed or sample_changed then
      line.note = notes[index]
      line.sample_key = samples[index]
      line.state_index = states[index]
      line.fine_index = fines[index]
      line.glide = index > 1 and not sample_changed
      if sample_changed and index > 1 then
        local state = states[index]
        if not retriggers[index] and input.continuous(states[index - 1], state) then
          if input.cycle_length then
            -- Keep the phase inside the cycle when the cycle length changes.
            local previous_cycle = input.cycle_length(states[index - 1])
            position = (position % previous_cycle) / previous_cycle * input.cycle_length(state)
          end
          -- 0Sxx starts the sample at xx/256 of its length (for 256 frames: at frame xx, verified by ear).
          local length = input.buffer_length(state)
          line.offset = math.floor(position * 256 / length) % 256
          position = line.offset * length / 256
        else
          position = 0
        end
      end
    end
    -- A note line (also a 0GFF glide) starts at full volume when its volume column is empty, so every note line
    -- carries the current volume (observed in Renoise: the looping noise of the pink - sometimes snare got loud).
    if volume_changed or line.note then
      line.volume = volumes[index]
    end
    if line.note or line.volume then
      data.lines[index] = line
    end

    local rate = input.sample_rate * 2 ^ ((played[index] - BASE_NOTE) / 12)
    position = (position + rate / input.frames_per_second) % input.buffer_length(states[index])
  end

  if input.note_off then
    data.lines[count + 1] = { note_off = true }
  end

  return data
end

---Builds the phrase of an AHX instrument for one triggering note.
---@param simulation AhxSimulation
---@param state_set AhxWaveStateSet
---@param simulation_index integer index of `simulation` in the state set
---@param trigger_note integer Renoise note the phrase plays
---@param frames_per_second number `Timing.frames_per_second`
---@param fine_steps integer fine tune steps per semitone (1 = semitones only)
---@param tuning integer index into `Tables.TUNINGS`
---@param slides integer[]|nil track portamento period per frame from the trigger on (the last value holds)
---@return AhxPhraseData
function PhraseBuilder.build(
  simulation,
  state_set,
  simulation_index,
  trigger_note,
  frames_per_second,
  fine_steps,
  tuning,
  slides
)
  slides = slides or {}
  local tempered = Tables.TUNINGS[tuning].tempered
  local frames, loop_start, loop_end, note_off = unrolled_frames(simulation, #slides)
  local track_ahx_note = trigger_note - NoteUsage.NOTE_OFFSET

  local pitches, states, volumes = {}, {}, {}
  for index, frame in ipairs(frames) do
    local ahx_note
    if frame.fixed then
      ahx_note = frame.instr_period
    else
      -- The replayer plays `performance note + track note - 1`.
      ahx_note = frame.instr_period + track_ahx_note - 1
    end
    -- The replayer adds the track portamento to every note except fixed performance notes.
    local slide = 0
    if not frame.fixed and #slides > 0 then
      slide = slides[math.min(index, #slides)]
    end
    pitches[index] = clamp(exact_pitch(ahx_note, frame.perf_slide_period + slide, tempered), 0, 119)
    -- Unrolled frames repeat the simulated loop, so their state index is the one of the simulated frame.
    states[index] = state_set.frame_states[simulation_index][PhraseBuilder.simulated_index(simulation, index)]
    volumes[index] = frame.volume * 2
  end

  return PhraseBuilder.from_frames({
    trigger_note = trigger_note,
    pitches = pitches,
    states = states,
    volumes = volumes,
    loop_start = loop_start,
    loop_end = loop_end,
    note_off = note_off,
    fine_steps = fine_steps,
    sample_rate = Tables.TUNINGS[tuning].sample_rate,
    frames_per_second = frames_per_second,
    buffer_length = function()
      return Tables.SAMPLE_BUFFER_LENGTH
    end,
    -- AHX keeps the playback position when the waveform changes; noise starts from its beginning.
    continuous = function(_, state)
      return state_set.states[state].waveform ~= Waves.NOISE
    end,
  })
end

return PhraseBuilder
