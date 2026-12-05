-- Creates Renoise instruments from AHX instruments: one sample per waveform state of the simulated notes, and one
-- phrase per triggered note that plays it frame by frame (sample switches, pitch, envelope volume). Triggers with a
-- square offset (9xx) or a following pitch slide get extra variant phrases.

local FilterPath = require('ahx.filter_path')
local PhraseBuilder = require('ahx.phrase_builder')
local Simulator = require('ahx.simulator')
local Timing = require('ahx.timing')
local WaveStates = require('ahx.wave_states')
local Waves = require('ahx.waves')
local FilterWriter = require('importer.filter_writer')
local PhraseSet = require('importer.phrase_set')
local PhraseWriter = require('importer.phrase_writer')
local ProcessSlicer = require('importer.process_slicer')
local ReleaseWriter = require('importer.release_writer')
local SampleWriter = require('importer.sample_writer')
local Util = require('importer.util')

local InstrumentWriter = {}

local INSTRUMENT_VOLUME_DB = PhraseSet.INSTRUMENT_VOLUME_DB
local START_PREFIX = PhraseSet.START_PREFIX
local FINE_STEPS_PER_SEMITONE = PhraseSet.FINE_STEPS_PER_SEMITONE
local FINE_TUNE_PER_SEMITONE = PhraseSet.FINE_TUNE_PER_SEMITONE

---Builds the plain phrases (one per note) and the variant phrases (9xx, baked slides) of an instrument.
---@param simulations AhxSimulation[]
---@param state_set AhxWaveStateSet
---@param simulation_by_offset table<integer, integer>
---@param usage AhxInstrumentUsage
---@param frames_per_second number
---@param fine_steps integer
---@param tuning integer index into `Tables.TUNINGS`
---@return AhxPhraseData[] phrases
---@return { data: AhxPhraseData, variant: AhxNoteVariant }[] variants
local function build_phrases(simulations, state_set, simulation_by_offset, usage, frames_per_second, fine_steps, tuning)
  local phrases = {}
  for index, note in ipairs(usage.notes) do
    phrases[index] = PhraseBuilder.build(simulations[1], state_set, 1, note, frames_per_second, fine_steps, tuning)
    phrases[index].simulation_index = 1
    ProcessSlicer.step()
  end

  local variants = {}
  for _, variant in ipairs(usage.variants) do
    local simulation_index = variant.square_offset and simulation_by_offset[variant.square_offset] or 1
    variants[#variants + 1] = {
      data = PhraseBuilder.build(
        simulations[simulation_index],
        state_set,
        simulation_index,
        variant.note,
        frames_per_second,
        fine_steps,
        tuning,
        variant.slides
      ),
      variant = variant,
    }
    variants[#variants].data.simulation_index = simulation_index
    ProcessSlicer.step()
  end
  return phrases, variants
end

---Fills an empty Renoise instrument with an AHX instrument.
---@param target renoise.Instrument
---@param song AhxSong
---@param number integer AHX instrument number (1-based like in AHX)
---@param plan AhxTimingPlan
---@param usage AhxInstrumentUsage
---@param report fun(name: string)
---@param options AhxImportOptions
---@return table<string, integer> variant phrase index by variant key
function InstrumentWriter.write(target, song, number, plan, usage, report, options)
  local instrument = song.instruments[number]
  local variant_count = #usage.variants
  usage = PhraseSet.fit_phrases(usage)
  local name = ('AHX %02d %s'):format(number, instrument.name)

  -- Simulation 1 is the plain note, the others start with a 9xx square offset.
  local simulations = { Simulator.run(song, instrument) }
  local simulation_by_offset = {}
  for _, offset in ipairs(usage.square_offsets) do
    simulations[#simulations + 1] = Simulator.run(song, instrument, { square_offset = offset })
    simulation_by_offset[offset] = #simulations
  end
  -- Renoise-filter path: a one-sided filter sweep without other sample changes is done by the Renoise filter, so the
  -- states are collected unfiltered (see `FilterPath`).
  local slides = false
  for _, variant in ipairs(usage.variants) do
    slides = slides or variant.slides ~= nil
  end
  local filter_side = FilterPath.analyze(simulations, instrument.wave_length, slides)
  local state_set = WaveStates.collect(simulations, instrument.wave_length, filter_side ~= nil)
  local frames_per_second = Timing.frames_per_second(plan)
  if filter_side then
    Util.log('%s: %s-pass filter sweep via Renoise filter', name, filter_side)
  end

  -- Phrases first: they decide which waveform state / fine tune pairs are needed as samples. When there are more
  -- pairs than the phrase instrument column can address, the fine tune gets coarser.
  local fine_steps = FINE_STEPS_PER_SEMITONE
  local phrases, variants, collector, crossfade_ms, switching
  local band_limited = options.rendering == 3
  local per_octave = band_limited
  while true do
    phrases, variants =
      build_phrases(simulations, state_set, simulation_by_offset, usage, frames_per_second, fine_steps, options.tuning)
    -- Phrases that switch samples start with a copy of their first sample, which gets a modulation set of its own
    -- (note start AHDSR, see `ReleaseWriter`); otherwise every sample starts a phrase.
    switching = not filter_side and PhraseSet.phrases_switch_samples(phrases, variants)
    -- The PWM crossfade only matters for phrases that switch samples; instruments with hard cut release keep their
    -- own release (see `ReleaseWriter`).
    crossfade_ms = 0
    if
      options.crossfade_ms > 0
      and switching
      and not (instrument.hard_cut_release ~= 0 and instrument.hard_cut_release_frames > 0)
    then
      crossfade_ms = options.crossfade_ms
    end
    collector = PhraseSet.collect_sample_keys(phrases, variants, filter_side ~= nil, switching, per_octave)
    if #collector.keys <= WaveStates.MAX_STATES then
      break
    end
    if fine_steps == 1 and not per_octave then
      -- The note start copies come on top of the waveform states, which can already use up the limit (filter sweep
      -- with PWM). Make room with a coarser filter resolution. The coarsest one leaves at most about 108 states, so
      -- states and copies fit then.
      local overflow = #collector.keys - WaveStates.MAX_STATES
      local coarser =
        WaveStates.collect(simulations, instrument.wave_length, filter_side ~= nil, #state_set.states - overflow)
      if #coarser.states >= #state_set.states then
        break
      end
      state_set = coarser
    else
      if fine_steps == 1 then
        -- Band-limited per octave does not fit: one band limit per sample (for its highest note) instead.
        per_octave = false
        fine_steps = FINE_STEPS_PER_SEMITONE * 2
        report('band-limited rendering per octave reduced (too many samples)')
      end
      fine_steps = fine_steps / 2
    end
    ProcessSlicer.step(('Instrument %02d: reducing fine tune'):format(number))
  end
  if #variants < variant_count then
    report('variant phrases beyond the phrase limit (played without slide / 9xx)')
  end
  if fine_steps < FINE_STEPS_PER_SEMITONE then
    report('fine pitch resolution reduced (too many waveform states)')
  end

  if options.fill_notes then
    ProcessSlicer.step(('Instrument %02d: filling up with notes'):format(number))
    local added = PhraseSet.fill_up(phrases, variants, collector, usage.center_note, function(note)
      local data =
        PhraseBuilder.build(simulations[1], state_set, 1, note, frames_per_second, fine_steps, options.tuning)
      data.simulation_index = 1
      return data
    end)
    Util.log(
      '%s: filled up with %d notes around %s (%d playable keys, %s..%s, %d samples)',
      name,
      added,
      PhraseWriter.note_name(usage.center_note),
      #phrases,
      PhraseWriter.note_name(phrases[1].note),
      PhraseWriter.note_name(phrases[#phrases].note),
      #collector.keys
    )
  end
  local sample_keys = collector.keys

  target:clear()
  target.name = name
  target.volume = math.db2lin(INSTRUMENT_VOLUME_DB)

  local sample_index = {}
  for index, key in ipairs(sample_keys) do
    local state = state_set.states[key.state_index]

    local sample = target:insert_sample_at(index)
    local sample_name = WaveStates.describe(state)
    if key.fine_index ~= 0 then
      sample_name = ('%s %+d/%d'):format(sample_name, key.fine_index, fine_steps)
    end
    if key.first or not switching then
      sample_name = START_PREFIX .. sample_name
    end
    if band_limited and state.waveform ~= Waves.NOISE and state.wave_length <= 5 then
      local cycle = Waves.cycle(state.waveform, state.filter_pos, state.wave_length, state.square_pos)
      SampleWriter.write_band_limited(sample, cycle, key.top_note + key.fine_index / fine_steps, sample_name, options)
    else
      local frames = Waves.voice_buffer(state.waveform, state.filter_pos, state.wave_length, state.square_pos)
      SampleWriter.write(sample, frames, sample_name, options)
    end
    -- sample.fine_tune has 128 steps per semitone (verified).
    sample.fine_tune = math.floor(key.fine_index * FINE_TUNE_PER_SEMITONE / fine_steps + 0.5)
    -- The note volume is the channel volume of the pattern (0Mxx), the envelope comes from the phrase.
    sample.volume = 1

    -- The phrase selects the samples. From the keyboard without phrase, only the first state plays: the others use
    -- velocity 0..0, which is not triggered as long as "Vel->Vol" stays enabled in the keyzone.
    -- The keyzone velocity range does not affect samples triggered by the phrase's instrument column (verified).
    local mapping = sample.sample_mapping
    mapping.note_range = { 0, 119 }
    mapping.velocity_range = index == 1 and { 0, 127 } or { 0, 0 }
    mapping.map_velocity_to_volume = true

    sample_index[key.key] = index
    ProcessSlicer.step(('Instrument %02d: %s'):format(number, sample.name))
  end

  -- Sample keys -> 0-based sample indices of the instrument column.
  local function resolve(data)
    for _, line in pairs(data.lines) do
      if line.sample_key then
        line.instrument = sample_index[line.sample_key] - 1
      end
    end
  end
  for _, data in ipairs(phrases) do
    resolve(data)
  end
  for _, variant in ipairs(variants) do
    resolve(variant.data)
  end

  local variant_index = PhraseWriter.write(target, phrases, variants, plan.phrase_lpb, name)

  if state_set.filter_step > 1 then
    report('filter resolution reduced (more than 255 waveform states)')
  end
  ReleaseWriter.write(target, instrument, frames_per_second, crossfade_ms, report)
  if options.crossfade_ms > 0 and instrument.hard_cut_release ~= 0 and instrument.hard_cut_release_frames > 0 then
    report('PWM crossfade (skipped for instruments with hard cut release)')
  end
  -- Before the Renoise-filter path: its sets start as copies of set 1, so they carry the note start AHDSR.
  local start_samples = {}
  for index, key in ipairs(sample_keys) do
    if key.first then
      start_samples[#start_samples + 1] = target.samples[index]
    end
  end
  ReleaseWriter.write_start(target, switching, start_samples, report)
  if filter_side then
    for index, key in ipairs(sample_keys) do
      local phrase = key.phrase
      local envelope =
        FilterPath.envelope(simulations[phrase.simulation_index], filter_side, phrase.note, options.tuning)
      FilterWriter.write(
        target,
        target.samples[index],
        filter_side,
        envelope,
        frames_per_second,
        options.filter_resonance,
        report,
        index == 1
      )
      ProcessSlicer.step(('Instrument %02d: filter %d of %d'):format(number, index, #sample_keys))
    end
  end
  return variant_index
end

---Writes all instruments of an AHX song into the current Renoise song. AHX instrument n becomes Renoise instrument n;
---the song's existing first instrument is reused, so no empty slots are left.
---@param song AhxSong
---@param plan AhxTimingPlan
---@param report fun(name: string) collects features that are not converted (yet)
---@param options AhxImportOptions
---@param usage table<integer, AhxInstrumentUsage> notes and variants per AHX instrument number (`NoteUsage`)
---@return table<integer, table<string, integer>> variant phrase indices by AHX instrument number
function InstrumentWriter.write_all(song, plan, report, options, usage)
  local rns = renoise.song()
  local variant_phrases = {}

  for number = 1, song.instrument_count do
    if number > #rns.instruments then
      rns:insert_instrument_at(number)
    end
    variant_phrases[number] =
      InstrumentWriter.write(rns.instruments[number], song, number, plan, usage[number], report, options)
  end
  return variant_phrases
end

return InstrumentWriter
