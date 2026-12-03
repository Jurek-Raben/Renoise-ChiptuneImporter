-- Creates Renoise instruments from Delta Music 2 instruments: synth instruments (a wave table that steps through waves
-- of the song, wave 0 is noise) and sampled instruments. One sample per wave (or the sample, or noise) with a fine
-- tune, and one phrase per triggered note that plays it frame by frame: waves, volume envelope and the vibrato table
-- of the instrument; the pattern's pitch changes (arpeggio, portamento, pitch bend, transposes of held notes) are baked
-- into variant phrases. The format-independent part is in `PaulaWriter`.

local Timing = require('ahx.timing')
local Dm2Replayer = require('dm2.replayer')
local Dm2Simulator = require('dm2.simulator')
local FcParser = require('fc.parser')
local PaulaWriter = require('importer.paula_writer')
local PhraseSet = require('importer.phrase_set')
local Util = require('importer.util')

local Dm2InstrumentWriter = {}

local REFERENCE_PERIOD = 856
local REFERENCE_NOTE = 36

---The distinct waves / samples of a simulation. Frames without one take the first; they are silent anyway.
---@param song Dm2Song
---@param instrument integer 0-based
---@param simulation Dm2Simulation
---@return PaulaStateSet|nil nil when the instrument plays nothing
local function collect_states(song, instrument, simulation)
  local result = { states = {}, frame_states = {} }
  local index_by_key = {}
  local first = nil
  local sample = song.samples[instrument]
  for frame_index, frame in ipairs(simulation.frames) do
    local key = frame.state
    if key then
      local index = index_by_key[key]
      if not index then
        local state
        if key == 'sample' then
          state = PaulaWriter.sample_state(
            key,
            FcParser.sample_data(song, sample.pointer, sample.length),
            sample.loop,
            sample.repeat_length
          )
        elseif key == 'noise' then
          state = PaulaWriter.noise_state(key, Dm2Simulator.noise_buffer())
        else
          state = PaulaWriter.wave_state(frame.wave, FcParser.sample_data(song, frame.wave * 256, frame.length))
        end
        index = #result.states + 1
        index_by_key[key] = index
        result.states[index] = state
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
  if state.id == 'sample' then
    return 'Sample'
  elseif state.id == 'noise' then
    return 'Noise'
  end
  return ('Wave %02d (%d)'):format(state.id, #state.cycle)
end

---True when an instrument plays something.
---@param song Dm2Song
---@param instrument integer
---@param simulation Dm2Simulation
---@return boolean
function Dm2InstrumentWriter.is_audible(song, instrument, simulation)
  return simulation.audible and collect_states(song, instrument, simulation) ~= nil
end

---Fills an empty Renoise instrument with a Delta Music 2 instrument.
---@param target renoise.Instrument
---@param song Dm2Song
---@param instrument integer 0-based
---@param plan AhxTimingPlan
---@param usage AhxInstrumentUsage
---@param report fun(name: string)
---@param options AhxImportOptions
---@param simulation Dm2Simulation
---@return table<string, integer> variant phrase index by variant key
function Dm2InstrumentWriter.write(target, song, instrument, plan, usage, report, options, simulation)
  local name = ('DM2 %02d'):format(instrument)
  target:clear()
  target.name = name
  target.volume = math.db2lin(PhraseSet.INSTRUMENT_VOLUME_DB)

  local state_set = collect_states(song, instrument, simulation)
  local variant_count = #usage.variants
  usage = PhraseSet.fit_phrases(usage)
  local frames_per_second = Timing.frames_per_second(plan)

  local function build(note, slides, limits, fine_steps)
    -- The table period of the note the phrase is built for (notes above 72 play the highest period, like 72).
    local note_period = Dm2Replayer.table_period(note + 1)
    return PaulaWriter.phrase(
      simulation,
      state_set,
      note,
      frames_per_second,
      fine_steps,
      options.tuning,
      slides,
      function(frame, _, slide, tempered)
        local period = math.max(1, note_period + slide + frame.vibrato)
        if tempered then
          return note + 12 * math.log(note_period / period) / math.log(2)
        end
        return REFERENCE_NOTE + 12 * math.log(REFERENCE_PERIOD / period) / math.log(2)
      end,
      limits
    )
  end

  return PaulaWriter.fill(target, {
    name = name,
    number = instrument + 1,
    state_set = state_set,
    usage = usage,
    variant_count = variant_count,
    plan = plan,
    frames_per_second = frames_per_second,
    report = report,
    options = options,
    build_plain = function(note, fine_steps)
      return build(note, nil, nil, fine_steps)
    end,
    build_variant = function(variant, fine_steps)
      return build(variant.note, variant.slides, variant.limits, fine_steps)
    end,
    describe = describe,
  })
end

---Writes the instruments of a Delta Music 2 song that the song plays and that are audible into the current Renoise
---song, numbered without gaps (the names keep the instrument number; the song's existing first instrument is reused).
---@param song Dm2Song
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@param usage table<integer, AhxInstrumentUsage> by instrument + 1
---@param simulation_of fun(instrument: integer): Dm2Simulation
---@param played table<integer, boolean> instruments (0-based) the song triggers
---@return table<integer, table<string, integer>> variant phrase indices by instrument + 1
---@return table<integer, integer> instrument_of Renoise instrument number by 0-based instrument
function Dm2InstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played)
  local rns = renoise.song()
  local variant_phrases, instrument_of = {}, {}
  local number = 0
  for instrument = 0, song.instrument_count - 1 do
    local simulation = played[instrument] and simulation_of(instrument)
    if not simulation then
      Util.log('DM2 %02d: never played, left out', instrument)
    elseif Dm2InstrumentWriter.is_audible(song, instrument, simulation) then
      number = number + 1
      if number > #rns.instruments then
        rns:insert_instrument_at(number)
      end
      instrument_of[instrument] = number
      variant_phrases[instrument + 1] = Dm2InstrumentWriter.write(
        rns.instruments[number],
        song,
        instrument,
        plan,
        usage[instrument + 1],
        report,
        options,
        simulation
      )
    else
      Util.log('DM2 %02d: silent, left out', instrument)
    end
  end
  return variant_phrases, instrument_of
end

return Dm2InstrumentWriter
