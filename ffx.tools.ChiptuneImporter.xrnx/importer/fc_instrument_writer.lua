-- Creates Renoise instruments from Future Composer sounds (a volume sequence with the frequency sequence it starts):
-- one sample per wave or sample the simulated note plays (with a fine tune), and one phrase per triggered note that
-- plays it frame by frame (wave changes, arpeggios, pitch bends, volume). Triggers with a following pattern
-- portamento or a note index outside the continuous scale get extra variant phrases. The format-independent part
-- (samples, phrases, fine tune) is in `PaulaWriter`.
--
-- Vibrato: the sound's vibrato is pattern vibrato 0Vxy, unless the phrases switch samples (wave sequences, slides):
-- Renoise's vibrato changes the pitch behind the phrase's back, so every switch started at a wrong 0Sxx phase and
-- sounded distorted (jochen hippel - shaolin training, FC 12 with a wave sweep). The vibrato of Future Composer
-- depends only on the sound and the note, so those phrases play it themselves (fine tune samples).

local Timing = require('ahx.timing')
local FcParser = require('fc.parser')
local FcTables = require('fc.tables')
local PaulaWriter = require('importer.paula_writer')
local PhraseSet = require('importer.phrase_set')
local Util = require('importer.util')

local FcInstrumentWriter = {}

---@param sample FcSample
---@return boolean
local function is_wave(sample)
  return sample.index >= FcParser.WAVE_BASE
    and sample.index < FcParser.PACK_SAMPLE_BASE
    and sample.repeat_length >= 1
end

---@param song FcSong
---@param sample FcSample
---@return PaulaState
local function create_state(song, sample)
  if is_wave(sample) then
    return PaulaWriter.wave_state(sample.index, FcParser.sample_data(song, sample.loop_pointer, sample.repeat_length))
  end
  return PaulaWriter.sample_state(
    sample.index,
    FcParser.sample_data(song, sample.pointer, sample.length),
    sample.loop,
    sample.repeat_length
  )
end

---The distinct waves and samples of a simulation. Frames without sample (before the first wave command) take the
---first one; they are silent anyway.
---@param song FcSong
---@param simulation FcSimulation
---@return PaulaStateSet|nil nil when the sound plays nothing
local function collect_states(song, simulation)
  local result = { states = {}, frame_states = {} }
  local index_by_sample = {}
  local first = nil
  for frame_index, frame in ipairs(simulation.frames) do
    local sample = frame.sample and song.samples[frame.sample]
    if sample and sample.length > 0 then
      local index = index_by_sample[sample.index]
      if not index then
        index = #result.states + 1
        index_by_sample[sample.index] = index
        result.states[index] = create_state(song, sample)
      end
      result.frame_states[frame_index] = index
      first = first or index
    end
  end
  if not first then
    return nil
  end
  local previous = first
  for frame_index = 1, #simulation.frames do
    previous = result.frame_states[frame_index] or previous
    result.frame_states[frame_index] = previous
  end
  return result
end

---@param state PaulaState
---@return string
local function describe(state)
  local index = state.id
  if state.wave then
    return ('Wave %02d (%d)'):format(index - FcParser.WAVE_BASE, #state.cycle)
  end
  if index >= FcParser.PACK_SAMPLE_BASE then
    local pack = index - FcParser.PACK_SAMPLE_BASE
    return ('Pack %d.%d'):format(math.floor(pack / FcParser.SAMPLE_COUNT), pack % FcParser.SAMPLE_COUNT)
  end
  return ('Sample %d'):format(index)
end

---@param value number
---@param low number
---@param high number
---@return number
local function clamp(value, low, high)
  return math.max(low, math.min(high, value))
end

---Builds the phrase of a sound for one triggering note.
---@param simulation FcSimulation
---@param state_set PaulaStateSet
---@param note_index integer note index the replayer plays (note + position transpose)
---@param trigger_note integer Renoise note the phrase plays
---@param frames_per_second number
---@param fine_steps integer
---@param tuning integer index into `Tables.TUNINGS`
---@param slides integer[]|nil pattern portamento period per frame from the trigger on (the last value holds)
---@return AhxPhraseData
local function build_phrase(
  simulation,
  state_set,
  note_index,
  trigger_note,
  frames_per_second,
  fine_steps,
  tuning,
  slides
)
  return PaulaWriter.phrase(
    simulation,
    state_set,
    trigger_note,
    frames_per_second,
    fine_steps,
    tuning,
    slides,
    function(frame, _, slide, tempered)
      local frame_index = FcTables.frame_index(note_index, frame.transpose)
      local vibrato = 0
      if state_set.bake_vibrato then
        -- The replayer doubles the vibrato offset once per 24 note indices below index 48.
        vibrato = frame.vibrato_offset * 2 ^ FcTables.vibrato_shift(frame_index)
      end
      -- The replayer adds vibrato, pitch bends and portamento to every note, also fixed ones, then clamps.
      local period = clamp(
        FcTables.PERIODS[frame_index] + vibrato + frame.bend + slide,
        FcTables.MIN_PERIOD,
        FcTables.MAX_PERIOD
      )
      return FcTables.pitch_of(frame_index, period, tempered)
    end
  )
end

---Fills an empty Renoise instrument with a Future Composer sound.
---@param target renoise.Instrument
---@param song FcSong
---@param sound integer 0-based sound number
---@param plan AhxTimingPlan
---@param usage AhxInstrumentUsage
---@param report fun(name: string)
---@param options AhxImportOptions
---@param simulation FcSimulation
---@return table<string, integer> variant phrase index by variant key
---@return boolean baked_vibrato the phrases play the vibrato (no pattern vibrato for this sound)
function FcInstrumentWriter.write(target, song, sound, plan, usage, report, options, simulation)
  local name = ('FC %02d'):format(sound)
  target:clear()
  target.name = name
  target.volume = math.db2lin(PhraseSet.INSTRUMENT_VOLUME_DB)

  local state_set = FcInstrumentWriter.is_audible(song, simulation) and collect_states(song, simulation)
  if not state_set then
    Util.log('%s: silent (plays no sample)', name)
    return {}, false
  end
  local variant_count = #usage.variants
  usage = PhraseSet.fit_phrases(usage)
  local frames_per_second = Timing.frames_per_second(plan)

  local function build_plain(note, fine_steps)
    return build_phrase(
      simulation,
      state_set,
      FcTables.canonical_index(note),
      note,
      frames_per_second,
      fine_steps,
      options.tuning
    )
  end

  local function build_variant(variant, fine_steps)
    local variant_simulation, variant_states = simulation, state_set
    if variant.start_frame then
      variant_simulation, variant_states = PaulaWriter.continuation(simulation, state_set, variant.start_frame)
    end
    return build_phrase(
      variant_simulation,
      variant_states,
      variant.note_index or FcTables.canonical_index(variant.note),
      variant.note,
      frames_per_second,
      fine_steps,
      options.tuning,
      variant.slides
    )
  end

  -- Phrases that switch samples play the vibrato themselves (see the top of this file).
  local baked_vibrato = false
  local vibrato_simulation = simulation.with_vibrato
  if vibrato_simulation and vibrato_simulation.has_vibrato then
    local phrases, variants = {}, {}
    for index, note in ipairs(usage.notes) do
      phrases[index] = build_plain(note, PhraseSet.FINE_STEPS_PER_SEMITONE)
    end
    for index, variant in ipairs(usage.variants) do
      variants[index] = { data = build_variant(variant, PhraseSet.FINE_STEPS_PER_SEMITONE) }
    end
    if PhraseSet.phrases_switch_samples(phrases, variants) then
      local vibrato_states = collect_states(song, vibrato_simulation)
      if vibrato_states and (vibrato_simulation.loop_start or not simulation.loop_start) then
        simulation = vibrato_simulation
        state_set = vibrato_states
        state_set.bake_vibrato = true
        baked_vibrato = true
        Util.log('%s: vibrato baked into the phrases (they switch samples)', name)
      elseif simulation.loop_start and simulation.loop_start > simulation.vibrato_delay then
        -- Wave cycle and vibrato together repeat only after more than 512 frames (cytax ice 02 intro, FC 01: a 64-frame
        -- wave sweep chain with a 10-frame vibrato). The frames without the vibrato in the loop detection keep the
        -- vibrato of their first pass, so the phrase loop repeats it with the wave cycle; the vibrato phase jumps at
        -- the loop end. Much closer than pattern vibrato, which shifts the phase of every wave step.
        state_set.bake_vibrato = true
        baked_vibrato = true
        Util.log('%s: vibrato baked into the phrases (repeats with the wave loop)', name)
      else
        report('vibrato as pattern vibrato although the phrases switch samples (no loop within 512 frames)')
      end
    end
  end

  local variant_index = PaulaWriter.fill(target, {
    name = name,
    number = sound + 1,
    state_set = state_set,
    usage = usage,
    variant_count = variant_count,
    plan = plan,
    frames_per_second = frames_per_second,
    report = report,
    options = options,
    build_plain = build_plain,
    build_variant = build_variant,
    describe = describe,
  })
  return variant_index, baked_vibrato
end

---Writes the sounds of a Future Composer song that the song plays and that are audible into the current Renoise song,
---numbered without gaps (the instrument names keep the sound number; the song's existing first instrument is reused).
---@param song FcSong
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@param usage table<integer, AhxInstrumentUsage> by sound + 1
---@param simulation_of fun(sound: integer): FcSimulation
---@param played table<integer, boolean> sounds (0-based) the song triggers
---@return table<integer, table<string, integer>> variant phrase indices by sound + 1 (`NoteUsage` instrument number)
---@return table<integer, boolean> baked_vibrato sounds whose phrases play the vibrato (by 0-based sound)
---@return table<integer, integer> instrument_of Renoise instrument number by 0-based sound (silent sounds: none)
function FcInstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played)
  local rns = renoise.song()
  local variant_phrases, baked_vibrato, instrument_of = {}, {}, {}
  local number = 0
  for sound = 0, song.instrument_count - 1 do
    -- Sounds the song never plays and silent sounds (no sample, or never audible) get no instrument; notes of silent
    -- sounds become note-offs.
    local simulation = played[sound] and simulation_of(sound)
    if not simulation then
      Util.log('FC %02d: never played, left out', sound)
    elseif FcInstrumentWriter.is_audible(song, simulation) then
      number = number + 1
      if number > #rns.instruments then
        rns:insert_instrument_at(number)
      end
      instrument_of[sound] = number
      variant_phrases[sound + 1], baked_vibrato[sound] = FcInstrumentWriter.write(
        rns.instruments[number],
        song,
        sound,
        plan,
        usage[sound + 1],
        report,
        options,
        simulation
      )
    else
      Util.log('FC %02d: silent (plays no sample), left out', sound)
    end
  end
  return variant_phrases, baked_vibrato, instrument_of
end

---True when a sound plays something (a sample with volume).
---@param song FcSong
---@param simulation FcSimulation
---@return boolean
function FcInstrumentWriter.is_audible(song, simulation)
  return simulation.audible and collect_states(song, simulation) ~= nil
end

return FcInstrumentWriter
