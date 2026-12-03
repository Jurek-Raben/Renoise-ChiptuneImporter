-- Creates Renoise instruments from SidMon 1 instruments: synth instruments (a list of 32-byte waves, some of which the
-- song's wave mixers change; every distinct wave becomes a sample, thinned out evenly when there are many) and sampled
-- instruments. One phrase per triggered note plays the waves, the envelope, the arpeggio, the pitch fall and the
-- phase shift of the instrument; notes the song changes (bends, the free-running counters, the attack effect) get
-- variant phrases with the recorded period and volume. The format-independent part is in `PaulaWriter`.

local PhraseBuilder = require('ahx.phrase_builder')
local Timing = require('ahx.timing')
local Sd1Replayer = require('sd1.replayer')
local Sd1Scan = require('sd1.scan')
local PaulaWriter = require('importer.paula_writer')
local PhraseSet = require('importer.phrase_set')
local Util = require('importer.util')

local Sd1InstrumentWriter = {}

-- Most distinct waves of one instrument: their fine tune copies and note start copies come on top (255 samples).
local MAX_WAVES = 64

local REFERENCE_PERIOD = 856
local REFERENCE_NOTE = 36

---@param song Sd1Song
---@param instrument integer
---@param simulation Sd1Simulation
---@return PaulaStateSet|nil
---@return boolean thinned
local function collect_states(song, instrument, simulation)
  local sample = song.samples[instrument] or song.samples[0]
  return PaulaWriter.collect_states(simulation.frames, MAX_WAVES, function(frame, index)
    if frame.state == 'sample' then
      local data = {}
      for offset = 0, sample.length - 1 do
        data[offset + 1] = song.memory[sample.pointer + offset] or 0
      end
      -- Without loop the replayer plays the empty wave after the sample.
      local loop_length = sample.loop_pointer ~= 0 and sample.repeat_length or 0
      return PaulaWriter.sample_state('sample', data, sample.loop, loop_length)
    end
    return PaulaWriter.wave_state(index, frame.cycle)
  end)
end

---The periods the instrument alone plays for a note, frame by frame (`count` frames, inside the loop beyond it).
---@param simulation Sd1Simulation
---@param note integer replayer note
---@param count integer
---@return integer[]
function Sd1InstrumentWriter.plain_periods(simulation, note, count)
  local periods = {}
  local last = Sd1Replayer.REFERENCE_PERIOD
  local frame_count = #simulation.frames
  for index = 1, count do
    local frame
    if index <= frame_count or simulation.loop_start then
      frame = simulation.frames[PhraseBuilder.simulated_index(simulation, index)]
    else
      frame = simulation.frames[frame_count]
    end
    local table_period = Sd1Replayer.table_period(simulation.finetune + frame.arpeggio + note)
    -- A note outside the table keeps the last period, like the replayer.
    if table_period ~= 0 then
      last = math.max(0, math.min(65535, table_period + frame.extra))
    end
    periods[index] = last
  end
  return periods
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
---@param song Sd1Song
---@param instrument integer
---@param simulation Sd1Simulation
---@return boolean
function Sd1InstrumentWriter.is_audible(song, instrument, simulation)
  return simulation.audible and collect_states(song, instrument, simulation) ~= nil
end

---Fills an empty Renoise instrument with a SidMon 1 instrument.
---@param target renoise.Instrument
---@param song Sd1Song
---@param instrument integer
---@param plan AhxTimingPlan
---@param usage AhxInstrumentUsage
---@param report fun(name: string)
---@param options AhxImportOptions
---@param simulation Sd1Simulation
---@return table<string, integer> variant phrase index by variant key
function Sd1InstrumentWriter.write(target, song, instrument, plan, usage, report, options, simulation)
  local name = ('SD1 %02d'):format(instrument)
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
  ---@param periods integer[]|nil recorded absolute periods (nil: the instrument's own)
  ---@param levels integer[]|nil recorded volumes
  local function build(note, periods, levels, fine_steps)
    local replayer_note = Sd1Scan.replayer_note(song, note)
    local own = periods or Sd1InstrumentWriter.plain_periods(simulation, replayer_note, 512)
    return PaulaWriter.phrase(
      simulation,
      state_set,
      note,
      frames_per_second,
      fine_steps,
      options.tuning,
      periods,
      function(_, index, slide, tempered)
        local period = math.max(1, periods and slide or own[math.min(index, #own)])
        if tempered then
          -- Relative to the note's own period in the instrument's table.
          local base = Sd1Replayer.table_period(simulation.finetune + replayer_note)
          if base ~= 0 then
            return note + 12 * math.log(base / period) / math.log(2)
          end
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

---Writes the instruments of a SidMon 1 song that the song plays and that are audible into the current Renoise song,
---numbered without gaps (the names keep the instrument number; the song's existing first instrument is reused).
---@param song Sd1Song
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@param usage table<integer, AhxInstrumentUsage> by instrument number
---@param simulation_of fun(instrument: integer): Sd1Simulation
---@param played table<integer, boolean> instruments the song starts
---@param instruments integer[] the instrument numbers to consider, in order
---@return table<integer, table<string, integer>> variant phrase indices by instrument
---@return table<integer, integer> instrument_of Renoise instrument number by instrument
function Sd1InstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played, instruments)
  local rns = renoise.song()
  local variant_phrases, instrument_of = {}, {}
  local number = 0
  for _, instrument in ipairs(instruments) do
    local simulation = played[instrument] and simulation_of(instrument)
    if not simulation then
      Util.log('SD1 %02d: never played, left out', instrument)
    elseif Sd1InstrumentWriter.is_audible(song, instrument, simulation) then
      number = number + 1
      if number > #rns.instruments then
        rns:insert_instrument_at(number)
      end
      instrument_of[instrument] = number
      variant_phrases[instrument] = Sd1InstrumentWriter.write(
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
      Util.log('SD1 %02d: silent, left out', instrument)
    end
  end
  return variant_phrases, instrument_of
end

return Sd1InstrumentWriter
