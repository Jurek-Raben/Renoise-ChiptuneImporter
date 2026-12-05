-- Import of a SidMon 1 song: the format part of the controller's workflow (see `Controller`). Builds the song inside
-- the process slicer: song setup, timing, song scan, instruments, patterns.

local NoteUsage = require('ahx.note_usage')
local PhraseBuilder = require('ahx.phrase_builder')
local Timing = require('ahx.timing')
local Dm2PatternConverter = require('dm2.pattern_converter')
local Sd1Scan = require('sd1.scan')
local Sd1Simulator = require('sd1.simulator')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local Sd1InstrumentWriter = require('importer.sd1_instrument_writer')
local SongSetup = require('importer.song_setup')
local TriggerProfiles = require('importer.trigger_profiles')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local Sd1Import = {}

Sd1Import.NAME = 'SidMon 1'
Sd1Import.EXTENSIONS = { 'sd1', 'sid1' }

---SidMon 1 songs have no name the import uses: the file name without extension.
---@param file_name string
---@return string
function Sd1Import.song_name(file_name)
  return (Widgets.basename(file_name):gsub('%.[^.]*$', ''))
end

---Header and BPM shown in the options dialog.
---@param song Sd1Song
---@param file_name string
---@return table info for `OptionsDialog.show`
function Sd1Import.dialog_info(song, file_name)
  return {
    title = 'Import SidMon 1 Song',
    subtitle = ('%s (SidMon 1)'):format(Widgets.basename(file_name)),
    song_bpm = Timing.plan_for_speeds(Sd1Scan.tempos(song), 1).bpm,
    row_name = 'SidMon row',
    filter = false,
  }
end

---True when the recorded period and volume of a trigger are those of the instrument alone.
---@param trigger table
---@param simulation Sd1Simulation
---@return boolean
local function plays_like_instrument(trigger, simulation)
  local periods = Sd1InstrumentWriter.plain_periods(simulation, trigger.replayer_note, #trigger.periods)
  local count = #simulation.frames
  for index = 1, #trigger.periods do
    local frame
    if index <= count or simulation.loop_start then
      frame = simulation.frames[PhraseBuilder.simulated_index(simulation, index)]
    else
      frame = simulation.frames[count]
    end
    if periods[index] ~= trigger.periods[index] or frame.volume ~= trigger.levels[index] then
      return false
    end
  end
  return true
end

---Builds the whole song. Runs inside the process slicer.
---@param song Sd1Song
---@param file_name string
---@param options AhxImportOptions
---@return table summary
function Sd1Import.build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import SidMon 1 Song')

  ProcessSlicer.step('Preparing song', true)
  SongSetup.prepare('SD1')
  rns.name = Sd1Import.song_name(file_name)
  -- Only the file name: the full path is private.
  rns.comments = { ('Imported from %s (SidMon 1) by %s'):format(Widgets.basename(file_name), Util.TOOL_NAME) }

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end

  local plan = Timing.with_bpm(Timing.plan_for_speeds(Sd1Scan.tempos(song), 1), options.target_bpm)
  -- Already now, so the song does not show the new document's BPM while importing (the pattern writer sets it again).
  rns.transport.bpm = plan.bpm
  if not plan.exact then
    report('speed combination (rows approximated)')
  end

  ProcessSlicer.step('Playing the song')
  local recording = Sd1Scan.run(song)
  if recording.truncated then
    report('song longer than 1000 positions (cut)')
  end

  local cache = {}
  local function simulation_of(instrument)
    cache[instrument] = cache[instrument] or Sd1Simulator.run(song, instrument)
    return cache[instrument]
  end

  -- Notes the instrument plays on its own use the plain phrase; the others keep their recorded profiles.
  local triggers, variants, played, instruments = {}, {}, {}, {}
  local highest = 0
  for _, trigger in ipairs(recording.triggers) do
    if trigger.instrument >= 1 and song.samples[trigger.instrument] then
      triggers[#triggers + 1] = trigger
      if not played[trigger.instrument] then
        played[trigger.instrument] = true
        instruments[#instruments + 1] = trigger.instrument
      end
      highest = math.max(highest, trigger.instrument)
      if plays_like_instrument(trigger, simulation_of(trigger.instrument)) then
        trigger.periods, trigger.levels = nil, nil
      else
        variants[#variants + 1] = trigger
      end
    end
  end
  table.sort(instruments)
  TriggerProfiles.share(variants, { 'periods', 'levels' })
  local usage, trigger_keys = NoteUsage.from_triggers({ instrument_count = highest }, triggers)

  local variant_phrases, instrument_of =
    Sd1InstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played, instruments)

  -- No pattern vibrato (the phrases play the recorded pitch), so one line per row is enough.
  local converter =
    Dm2PatternConverter.new(plan, report, variant_phrases, trigger_keys, instrument_of, recording.initial_speed)
  local summary = PatternWriter.write(recording, converter, plan, 1, recording.initial_speed)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  rns.name = Sd1Import.song_name(file_name)
  return summary
end

return Sd1Import
