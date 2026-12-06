-- Shared by the instrument writers of the sample-based formats (Future Composer, Delta Music 2): sample states (synth
-- waves, samples, noise), phrases from simulated frames, and filling a Renoise instrument with samples and phrases.
--
-- Synth waves are short loops: the cycle is repeated to the shortest whole number of cycles of at least 256 frames,
-- so a sample offset 0Sxx (xx/256 of the length) addresses the playback position to about one frame. Samples play
-- once from the start and then their loop, like Paula.
--
-- SID phrases can play their pulse width as detuned sawtooths (import option, `PhraseBuilder`): those phrases get a
-- second note column with an inverted sawtooth of their own, whose modulation set holds the pitch envelope
-- (`DetuneWriter`).

local PhraseBuilder = require('ahx.phrase_builder')
local Tables = require('ahx.tables')
local WaveStates = require('ahx.wave_states')
local DetuneWriter = require('importer.detune_writer')
local PhraseSet = require('importer.phrase_set')
local PhraseWriter = require('importer.phrase_writer')
local ProcessSlicer = require('importer.process_slicer')
local ReleaseWriter = require('importer.release_writer')
local SampleWriter = require('importer.sample_writer')
local Util = require('importer.util')

local PaulaWriter = {}

-- A repeat this short (one word) marks "no loop".
PaulaWriter.MIN_LOOP_LENGTH = 4

-- These formats have no hard cut (see `ReleaseWriter.write`).
local NO_HARD_CUT = { hard_cut_release = 0, hard_cut_release_frames = 0 }

-- Fade-in of the note start: many sounds start a drum sample abruptly for one frame and then restart into the actual
-- sound; Renoise starts samples hard (the reference player crossfades every DMA start). 1 ms removes the edge without
-- softening the attack (jochen hippel - shaolin training, chambers of shaolin).
local NOTE_START_FADE_MS = 1

-- Index of the band-limited rendering in Preferences.RENDERINGS.
local BAND_LIMITED = 3

-- Base note of the samples, see `SampleWriter`.
local BASE_NOTE = 48

---@class PaulaState
---@field id any identifies the state for `describe`
---@field wave boolean a synth wave (looped cycle, phase kept across wave changes)
---@field one_shot boolean a sample that Paula plays to the end of its first pass before a wave change takes effect
---@field cycle number[]|nil one cycle of a synth wave
---@field cycles integer|nil cycles in the buffer
---@field buffer number[] frames written into the sample
---@field buffer_length integer
---@field loop_start integer|nil 0-based loop start of a sample
---@field loop_length integer|nil

---@class PaulaStateSet
---@field states PaulaState[]
---@field frame_states integer[] state index per simulated frame
---@field bake_vibrato boolean|nil (Future Composer) the phrases play the vibrato

---A synth wave: the cycle repeated to at least 256 frames.
---@param id any
---@param cycle number[]
---@return PaulaState
function PaulaWriter.wave_state(id, cycle)
  local cycle_length = #cycle
  local cycles = math.ceil(Tables.SAMPLE_BUFFER_LENGTH / cycle_length)
  local buffer = {}
  for index = 1, cycles * cycle_length do
    buffer[index] = cycle[(index - 1) % cycle_length + 1]
  end
  -- ASSUMPTION: 0Sxx starts at xx/256 of the sample length also when the length is no multiple of 256.
  return {
    id = id,
    wave = true,
    one_shot = false,
    cycle = cycle,
    cycles = cycles,
    buffer = buffer,
    buffer_length = #buffer,
  }
end

---A sample: played once from the start, then its loop (none when the repeat is one word).
---@param id any
---@param data number[]
---@param loop integer loop start (bytes from the start)
---@param repeat_length integer loop length in bytes
---@return PaulaState
function PaulaWriter.sample_state(id, data, loop, repeat_length)
  local state = { id = id, wave = false, one_shot = true, buffer = data, buffer_length = #data }
  if repeat_length >= PaulaWriter.MIN_LOOP_LENGTH and loop + repeat_length <= #data then
    state.loop_start = loop
    state.loop_length = repeat_length
  end
  return state
end

---A looped buffer without phase (noise): every switch starts it anew.
---@param id any
---@param data number[]
---@return PaulaState
function PaulaWriter.noise_state(id, data)
  return {
    id = id,
    wave = false,
    one_shot = false,
    buffer = data,
    buffer_length = #data,
    loop_start = 0,
    loop_length = #data,
  }
end

---The distinct states of simulated frames (`frame.state` keys), thinned out evenly to at most `max_states` in the
---order they first play; every other state plays the last kept one before it. Frames without state take the previous
---one (the first at the start).
---@param frames table[] with `state` (string key or nil)
---@param max_states integer
---@param make_state fun(frame: table, index: integer): PaulaState the state of the first frame with a key
---@return PaulaStateSet|nil nil when no frame has a state
---@return boolean thinned
function PaulaWriter.collect_states(frames, max_states, make_state)
  local order, first_frame, index_by_key = {}, {}, {}
  for _, frame in ipairs(frames) do
    if frame.state and not index_by_key[frame.state] then
      order[#order + 1] = frame.state
      index_by_key[frame.state] = #order
      first_frame[#order] = frame
    end
  end
  if #order == 0 then
    return nil, false
  end
  local count = #order
  local thinned = count > max_states
  local result = { states = {}, frame_states = {} }
  local kept_of = {}
  for position = 1, count do
    local keep = not thinned
      or math.floor((position - 1) * max_states / count) ~= math.floor((position - 2) * max_states / count)
    if keep or #result.states == 0 then
      result.states[#result.states + 1] = make_state(first_frame[position], #result.states)
    end
    kept_of[position] = #result.states
  end
  local previous = kept_of[1]
  for frame_index, frame in ipairs(frames) do
    if frame.state then
      previous = kept_of[index_by_key[frame.state]]
    end
    result.frame_states[frame_index] = previous
  end
  return result, thinned
end

---@param value number
---@param low number
---@param high number
---@return number
local function clamp(value, low, high)
  return math.max(low, math.min(high, value))
end

---A wave change without restart does not stop a playing sample: Paula plays the sample to the end of its first pass
---(at the new pitch) and only then the new wave. Kicks use this: a drum sample started high and pitched down by the
---next frame (cytax ice 02 intro, FC 03). Switching at once cut the kick after one frame.
---Rewrites the states of those frames to the playing sample until its first pass is over.
---@param states integer[] state per frame (changed in place)
---@param retriggers boolean[]
---@param pitches number[] Renoise pitch per frame
---@param state_set PaulaStateSet
---@param sample_rate number rate of the samples at their base note
---@param frames_per_second number
local function hold_samples(states, retriggers, pitches, state_set, sample_rate, frames_per_second)
  local playing, position = states[1], 0
  for index = 1, #states do
    local requested = states[index]
    if index == 1 or retriggers[index] then
      playing, position = requested, 0
    elseif requested ~= playing then
      local entry = state_set.states[playing]
      if not entry.one_shot or position >= entry.buffer_length then
        playing, position = requested, 0
      end
    end
    states[index] = playing
    position = position + sample_rate * 2 ^ ((pitches[index] - BASE_NOTE) / 12) / frames_per_second
  end
end

---Builds the phrase of a simulated note. The frames of the simulation need `volume` (0..64) and `restart`.
---@param simulation { frames: table[], loop_start: integer|nil, loop_end: integer|nil }
---@param state_set PaulaStateSet
---@param trigger_note integer Renoise note the phrase plays
---@param frames_per_second number
---@param fine_steps integer
---@param tuning integer index into `Tables.TUNINGS`
---@param slides integer[]|nil pattern period offset per frame from the trigger on (the last value holds)
---@param pitch_of fun(frame: table, index: integer, slide: integer, tempered: boolean): number Renoise pitch of a frame
---@param limits integer[]|nil volume limit (0..64) per frame from the trigger on (the last value holds)
---@param levels integer[]|nil volume (0..64) per frame from the trigger on, instead of the simulation's (the last value
---holds)
---@param companion PaulaState|nil pulse width as detuned sawtooths (SID): the inverted sawtooth of column 2; the frames
---of the pulse section carry `detune_width` (0..1) and play a sawtooth state (see `PhraseBuilder`)
---@return AhxPhraseData
function PaulaWriter.phrase(
  simulation,
  state_set,
  trigger_note,
  frames_per_second,
  fine_steps,
  tuning,
  slides,
  pitch_of,
  limits,
  levels,
  companion
)
  slides = slides or {}
  limits = limits or {}
  levels = levels or {}
  local tempered = Tables.TUNINGS[tuning].tempered
  local sample_rate = Tables.TUNINGS[tuning].sample_rate
  -- Recorded profiles must not run inside the loop: an audible steady state repeats until they are over.
  local frames, loop_start, loop_end, note_off =
    PhraseBuilder.unroll(simulation, math.max(#slides, #limits, #levels))
  local pitches, states, volumes, retriggers, widths = {}, {}, {}, {}, {}
  for index, frame in ipairs(frames) do
    widths[index] = frame.detune_width
    local slide = #slides > 0 and slides[math.min(index, #slides)] or 0
    pitches[index] = clamp(pitch_of(frame, index, slide, tempered), 0, 119)
    states[index] = state_set.frame_states[PhraseBuilder.simulated_index(simulation, index)]
    local volume = frame.volume
    if #levels > 0 then
      volume = levels[math.min(index, #levels)]
    end
    if #limits > 0 then
      volume = math.min(volume, limits[math.min(index, #limits)])
    end
    volumes[index] = volume * 2
    retriggers[index] = frame.restart
  end
  hold_samples(states, retriggers, pitches, state_set, sample_rate, frames_per_second)
  return PhraseBuilder.from_frames({
    trigger_note = trigger_note,
    pitches = pitches,
    states = states,
    volumes = volumes,
    retriggers = retriggers,
    loop_start = loop_start,
    loop_end = loop_end,
    note_off = note_off,
    fine_steps = fine_steps,
    sample_rate = sample_rate,
    frames_per_second = frames_per_second,
    buffer_length = function(state)
      return state_set.states[state].buffer_length
    end,
    -- A wave change takes effect at the end of the playing cycle, so the new wave continues seamlessly at the phase
    -- the old one would have had. Phrase lines can only switch at frame boundaries; keeping the phase inside the cycle
    -- is the closest match (starting each wave at phase 0 jumped the phase on every wave step and sounded like ring
    -- modulation: jochen hippel - shaolin training, FC 00). Restarts come as `retriggers`, and samples never switch by
    -- pitch (`glide_only`).
    continuous = function(previous, state)
      return state_set.states[previous].wave and state_set.states[state].wave
    end,
    cycle_length = function(state)
      local entry = state_set.states[state]
      return entry.wave and #entry.cycle or entry.buffer_length
    end,
    -- Samples and noise keep playing through pitch changes (a switch would restart them): only the note changes
    -- (0GFF).
    glide_only = function(state)
      return not state_set.states[state].wave
    end,
    companion = companion and {
      widths = widths,
      cycle_length = #companion.cycle,
      buffer_length = companion.buffer_length,
    } or nil,
  })
end

---The simulation from a frame on (a continuation of a running note), with the state set's frame states remapped to it.
---@param simulation { frames: table[], loop_start: integer|nil, loop_end: integer|nil }
---@param state_set PaulaStateSet
---@param start integer first simulated frame
---@return table simulation
---@return PaulaStateSet state_set
function PaulaWriter.continuation(simulation, state_set, start)
  local frames, frame_states = {}, {}
  local function add(index)
    frames[#frames + 1] = simulation.frames[index]
    frame_states[#frame_states + 1] = state_set.frame_states[index]
  end
  local loop_start, loop_end = simulation.loop_start, simulation.loop_end
  start = math.max(1, math.min(start, #simulation.frames))
  local result = {}
  if loop_start and start > loop_start then
    -- Inside the loop: the loop rotated to start there.
    for index = start, loop_end do
      add(index)
    end
    for index = loop_start, start - 1 do
      add(index)
    end
    result.loop_start, result.loop_end = 1, #frames
  else
    for index = start, #simulation.frames do
      add(index)
    end
    if loop_start then
      result.loop_start, result.loop_end = loop_start - start + 1, loop_end - start + 1
    end
  end
  if result.loop_start == 1 then
    -- The first line carries the note: inside the loop it would retrigger the sample on every pass (a 2-line steady
    -- state rattled at 25 Hz and hid the pitch: cytax ice 02 intro, FC 10). The same frames with the loop one later.
    frames[#frames + 1] = frames[1]
    frame_states[#frame_states + 1] = frame_states[1]
    result.loop_start, result.loop_end = 2, #frames
  end
  result.frames = frames
  return result, { states = state_set.states, frame_states = frame_states, bake_vibrato = state_set.bake_vibrato }
end

---@class PaulaInstrumentSpec
---@field name string instrument name
---@field number integer instrument number for the progress dialog
---@field state_set PaulaStateSet
---@field usage AhxInstrumentUsage already fitted into the phrase limit (`PhraseSet.fit_phrases`)
---@field variant_count integer variants before fitting
---@field plan AhxTimingPlan
---@field frames_per_second number
---@field report fun(name: string)
---@field options AhxImportOptions
---@field build_plain fun(note: integer, fine_steps: integer): AhxPhraseData
---@field build_variant fun(variant: AhxNoteVariant, fine_steps: integer): AhxPhraseData
---@field describe fun(state: PaulaState): string sample name
---@field companion_state PaulaState|nil the inverted sawtooth of the phrases with detuned sawtooths (SID)

---Phrases with detuned sawtooths (each has a column 2 sample of its own).
---@param phrases AhxPhraseData[]
---@param variants { data: AhxPhraseData }[]
---@return AhxPhraseData[]
local function companion_phrases(phrases, variants)
  local result = {}
  for _, data in ipairs(phrases) do
    if data.companion then
      result[#result + 1] = data
    end
  end
  for _, variant in ipairs(variants) do
    if variant.data.companion then
      result[#result + 1] = variant.data
    end
  end
  return result
end

---Builds the phrases (coarsening the fine tune until the samples fit), fills up free slots, writes the samples, the
---phrases and the volume AHDSRs into an empty instrument.
---@param target renoise.Instrument
---@param spec PaulaInstrumentSpec
---@return table<string, integer> variant phrase index by variant key
function PaulaWriter.fill(target, spec)
  local options, report, state_set, usage = spec.options, spec.report, spec.state_set, spec.usage
  local has_samples = false
  for _, state in ipairs(state_set.states) do
    has_samples = has_samples or not state.wave
  end

  local function build_all(fine_steps)
    local phrases = {}
    for index, note in ipairs(usage.notes) do
      phrases[index] = spec.build_plain(note, fine_steps)
      ProcessSlicer.step()
    end
    local variants = {}
    for _, variant in ipairs(usage.variants) do
      variants[#variants + 1] = { data = spec.build_variant(variant, fine_steps), variant = variant }
      ProcessSlicer.step()
    end
    return phrases, variants
  end

  local fine_steps = PhraseSet.FINE_STEPS_PER_SEMITONE
  local band_limited = options.rendering == BAND_LIMITED
  -- One band limit per octave only for synth waves: copies of samples per octave would only cost memory.
  local per_octave = band_limited and not has_samples
  local phrases, variants, collector, switching, companions
  while true do
    phrases, variants = build_all(fine_steps)
    switching = PhraseSet.phrases_switch_samples(phrases, variants)
    collector = PhraseSet.collect_sample_keys(phrases, variants, false, switching, per_octave)
    -- Every phrase with detuned sawtooths needs a column 2 sample of its own.
    companions = companion_phrases(phrases, variants)
    if #collector.keys + #companions <= WaveStates.MAX_STATES then
      break
    end
    if fine_steps == 1 then
      if not per_octave then
        report('too many samples in one instrument (some notes play another sample)')
        break
      end
      per_octave = false
      fine_steps = PhraseSet.FINE_STEPS_PER_SEMITONE * 2
      report('band-limited rendering per octave reduced (too many samples)')
    end
    fine_steps = fine_steps / 2
    ProcessSlicer.step(('Instrument %02d: reducing fine tune'):format(spec.number))
  end
  if #variants < spec.variant_count then
    report('variant phrases beyond the phrase limit (played without slide)')
  end
  if fine_steps < PhraseSet.FINE_STEPS_PER_SEMITONE then
    report('fine pitch resolution reduced (too many waves)')
  end
  local crossfade_ms = (options.crossfade_ms > 0 and switching) and options.crossfade_ms or 0

  if options.fill_notes then
    ProcessSlicer.step(('Instrument %02d: filling up with notes'):format(spec.number))
    local added = PhraseSet.fill_up(phrases, variants, collector, usage.center_note, function(note)
      return spec.build_plain(note, fine_steps)
    end)
    Util.log(
      '%s: filled up with %d notes around %s (%d playable keys, %d samples)',
      spec.name,
      added,
      PhraseWriter.note_name(usage.center_note),
      #phrases,
      #collector.keys
    )
  end

  local sample_index = {}
  local count = math.min(#collector.keys, WaveStates.MAX_STATES - #companions)
  for index = 1, count do
    local key = collector.keys[index]
    local state = state_set.states[key.state_index]
    local sample = target:insert_sample_at(index)
    local sample_name = spec.describe(state)
    if key.fine_index ~= 0 then
      sample_name = ('%s %+d/%d'):format(sample_name, key.fine_index, fine_steps)
    end
    if key.first or not switching then
      sample_name = PhraseSet.START_PREFIX .. sample_name
    end
    if state.wave and band_limited then
      local top_pitch = key.top_note + key.fine_index / fine_steps
      SampleWriter.write_band_limited(sample, state.cycle, top_pitch, sample_name, options, state.cycles)
    elseif state.wave then
      SampleWriter.write(sample, state.buffer, sample_name, options)
    else
      SampleWriter.write(sample, state.buffer, sample_name, options, {
        loop_start = state.loop_start,
        loop_length = state.loop_length,
        no_loop = state.loop_start == nil,
        -- Band-limited rendering needs a cycle; samples are smoothed instead.
        smoothed = band_limited,
      })
    end
    sample.fine_tune = math.floor(key.fine_index * PhraseSet.FINE_TUNE_PER_SEMITONE / fine_steps + 0.5)
    sample.volume = 1

    -- The phrase selects the samples; from the keyboard without phrase only the first one plays (see the AHX writer).
    local mapping = sample.sample_mapping
    mapping.note_range = { 0, 119 }
    mapping.velocity_range = index == 1 and { 0, 127 } or { 0, 0 }
    mapping.map_velocity_to_volume = true

    sample_index[key.key] = index
    ProcessSlicer.step(('Instrument %02d: %s'):format(spec.number, sample.name))
  end

  -- Column 2 of the phrases with detuned sawtooths: an inverted sawtooth of its own per phrase (its modulation set
  -- holds the phrase's pitch envelope), behind the samples of column 1.
  for number, data in ipairs(companions) do
    local index = count + number
    local state = spec.companion_state
    local sample = target:insert_sample_at(index)
    local sample_name = ('%s #%d'):format(spec.describe(state), number)
    if band_limited then
      SampleWriter.write_band_limited(sample, state.cycle, data.companion.top_pitch, sample_name, options, state.cycles)
    else
      SampleWriter.write(sample, state.buffer, sample_name, options)
    end
    sample.volume = 1
    local mapping = sample.sample_mapping
    mapping.note_range = { 0, 119 }
    mapping.velocity_range = { 0, 0 }
    mapping.map_velocity_to_volume = true
    data.companion.instrument = index - 1
    for _, line in pairs(data.companion_lines) do
      if line.note then
        line.instrument = index - 1
      end
    end
    ProcessSlicer.step(('Instrument %02d: %s'):format(spec.number, sample.name))
  end

  -- Sample keys -> 0-based sample indices of the instrument column (keys beyond the sample limit play the last one).
  local function resolve(data)
    for _, line in pairs(data.lines) do
      if line.sample_key then
        line.instrument = (sample_index[line.sample_key] or count) - 1
      end
    end
  end
  for _, data in ipairs(phrases) do
    resolve(data)
  end
  for _, variant in ipairs(variants) do
    resolve(variant.data)
  end

  local variant_index = PhraseWriter.write(target, phrases, variants, spec.plan.phrase_lpb, spec.name)

  ReleaseWriter.write(target, NO_HARD_CUT, spec.frames_per_second, crossfade_ms, report)
  local start_samples = {}
  for index = 1, count do
    if collector.keys[index].first then
      start_samples[#start_samples + 1] = target.samples[index]
    end
  end
  ReleaseWriter.write_start(target, switching, start_samples, report, NOTE_START_FADE_MS)

  -- The pitch envelopes of column 2, each in a copy of the set of the column 1 sample it starts with (same volume
  -- AHDSR: crossfade or note start).
  for number, data in ipairs(companions) do
    local base = nil
    for index = data.companion.first, 1, -1 do
      local line = data.lines[index]
      if line and line.instrument then
        base = target.samples[line.instrument + 1]
        break
      end
    end
    DetuneWriter.write(target, target.samples[count + number], base, data.companion, spec.frames_per_second, report)
  end
  if #companions > 0 then
    Util.log('%s: %d phrases play the pulse width as detuned sawtooths', spec.name, #companions)
  end
  return variant_index
end

return PaulaWriter
