-- Creates Renoise instruments from SoundMon instruments: synth instruments, whose wave the replayer changes in place
-- (envelope, effect, modulation: every distinct wave becomes a sample, thinned out evenly when there are many), and
-- sampled instruments. One phrase per triggered note plays the waves, the ADSR volume and the LFO; notes whose period
-- or volume the song changes (arpeggio, vibrato, slides, legato notes, volume options) get variant phrases with the
-- recorded profiles. The format-independent part is in `PaulaWriter`.

local Timing = require('ahx.timing')
local BpReplayer = require('bp.replayer')
local PaulaWriter = require('importer.paula_writer')
local PhraseSet = require('importer.phrase_set')
local Util = require('importer.util')

local BpInstrumentWriter = {}

-- Most distinct waves of one instrument: their fine tune copies and note start copies come on top (255 samples).
local MAX_WAVES = 64

local REFERENCE_PERIOD = 856
local REFERENCE_NOTE = 36

---The distinct waves / the sample of a simulation, thinned out evenly to at most MAX_WAVES.
---@param song BpSong
---@param instrument integer
---@param simulation BpSimulation
---@return PaulaStateSet|nil nil when the instrument plays nothing
---@return boolean thinned
local function collect_states(song, instrument, simulation)
  local sample = song.samples[instrument] or song.samples[0]
  return PaulaWriter.collect_states(simulation.frames, MAX_WAVES, function(frame, index)
    if frame.state == 'sample' then
      local data = {}
      for offset = 0, sample.length - 1 do
        data[offset + 1] = song.memory[sample.pointer + offset] or 0
      end
      local loop_length = sample.repeat_length ~= 2 and sample.repeat_length or 0
      return PaulaWriter.sample_state('sample', data, sample.loop, loop_length)
    end
    return PaulaWriter.wave_state(index, frame.cycle)
  end)
end

---@param state PaulaState
---@return string
local function describe(state)
  if state.id == 'sample' then
    return 'Sample'
  end
  return ('Wave %02d (%d)'):format(state.id, #state.cycle)
end

---True when an instrument plays something.
---@param song BpSong
---@param instrument integer
---@param simulation BpSimulation
---@return boolean
function BpInstrumentWriter.is_audible(song, instrument, simulation)
  return simulation.audible and collect_states(song, instrument, simulation) ~= nil
end

---Fills an empty Renoise instrument with a SoundMon instrument.
---@param target renoise.Instrument
---@param song BpSong
---@param instrument integer 1..15
---@param plan AhxTimingPlan
---@param usage AhxInstrumentUsage
---@param report fun(name: string)
---@param options AhxImportOptions
---@param simulation BpSimulation
---@return table<string, integer> variant phrase index by variant key
function BpInstrumentWriter.write(target, song, instrument, plan, usage, report, options, simulation)
  local name = ('BP %02d'):format(instrument)
  target:clear()
  target.name = name
  target.volume = math.db2lin(PhraseSet.INSTRUMENT_VOLUME_DB)

  local state_set, thinned = collect_states(song, instrument, simulation)
  if thinned then
    report('synth waves thinned out (more than 64 different waves in one instrument)')
  end
  local variant_count = #usage.variants
  usage = PhraseSet.fit_phrases(usage)
  local frames_per_second = Timing.frames_per_second(plan)

  ---@param note integer Renoise note
  ---@param periods integer[]|nil recorded period offsets (nil: the instrument's own)
  ---@param levels integer[]|nil recorded volumes
  local function build(note, periods, levels, fine_steps)
    local note_period = BpReplayer.period_of(note - BpReplayer.NOTE_TO_PERIOD_INDEX)
    return PaulaWriter.phrase(
      simulation,
      state_set,
      note,
      frames_per_second,
      fine_steps,
      options.tuning,
      periods,
      function(frame, _, slide, tempered)
        local offset = periods and slide or frame.offset
        local period = math.max(1, note_period + offset)
        if tempered then
          return note + 12 * math.log(note_period / period) / math.log(2)
        end
        return REFERENCE_NOTE + 12 * math.log(REFERENCE_PERIOD / period) / math.log(2)
      end,
      nil,
      levels
    )
  end

  return PaulaWriter.fill(target, {
    name = name,
    number = instrument,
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
      return build(variant.note, variant.periods, variant.levels, fine_steps)
    end,
    describe = describe,
  })
end

---Writes the instruments of a SoundMon song that the song plays and that are audible into the current Renoise song,
---numbered without gaps (the names keep the instrument number; the song's existing first instrument is reused).
---@param song BpSong
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@param usage table<integer, AhxInstrumentUsage> by instrument 1..15
---@param simulation_of fun(instrument: integer): BpSimulation
---@param played table<integer, boolean> instruments the song starts
---@return table<integer, table<string, integer>> variant phrase indices by instrument
---@return table<integer, integer> instrument_of Renoise instrument number by instrument
function BpInstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played)
  local rns = renoise.song()
  local variant_phrases, instrument_of = {}, {}
  local number = 0
  for instrument = 1, song.instrument_count do
    local simulation = played[instrument] and simulation_of(instrument)
    if not simulation then
      Util.log('BP %02d: never played, left out', instrument)
    elseif BpInstrumentWriter.is_audible(song, instrument, simulation) then
      number = number + 1
      if number > #rns.instruments then
        rns:insert_instrument_at(number)
      end
      instrument_of[instrument] = number
      variant_phrases[instrument] = BpInstrumentWriter.write(
        rns.instruments[number],
        song,
        instrument,
        plan,
        usage[instrument],
        report,
        options,
        simulation
      )
    else
      Util.log('BP %02d: silent, left out', instrument)
    end
  end
  return variant_phrases, instrument_of
end

return BpInstrumentWriter
