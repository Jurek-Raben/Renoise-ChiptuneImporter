-- Import of a Delta Music 2 song: the format part of the controller's workflow (see `Controller`). Builds the song
-- inside the process slicer: song setup, timing, song scan, instruments, patterns.

local NoteUsage = require('ahx.note_usage')
local Timing = require('ahx.timing')
local Dm2PatternConverter = require('dm2.pattern_converter')
local Dm2Scan = require('dm2.scan')
local Dm2Simulator = require('dm2.simulator')
local Dm2InstrumentWriter = require('importer.dm2_instrument_writer')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local SongSetup = require('importer.song_setup')
local TriggerProfiles = require('importer.trigger_profiles')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local Dm2Import = {}

Dm2Import.NAME = 'Delta Music 2'
Dm2Import.EXTENSIONS = { 'dm2' }

---Delta Music 2 songs have no name: the file name without extension.
---@param file_name string
---@return string
function Dm2Import.song_name(file_name)
  return (Widgets.basename(file_name):gsub('%.[^.]*$', ''))
end

---Header and BPM shown in the options dialog.
---@param song Dm2Song
---@param file_name string
---@return table info for `OptionsDialog.show`
function Dm2Import.dialog_info(song, file_name)
  return {
    title = 'Import Delta Music 2 Song',
    subtitle = ('%s (Delta Music 2)'):format(Widgets.basename(file_name)),
    song_bpm = Timing.plan_for_speeds(Dm2Scan.tempos(song), 1).bpm,
    row_name = 'DM2 row',
    filter = false,
  }
end

---Builds the whole song. Runs inside the process slicer.
---@param song Dm2Song
---@param file_name string
---@param options AhxImportOptions
---@return table summary
function Dm2Import.build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import Delta Music 2 Song')

  ProcessSlicer.step('Preparing song', true)
  SongSetup.prepare('DM2')
  rns.name = Dm2Import.song_name(file_name)
  -- Only the file name: the full path is private.
  rns.comments = { ('Imported from %s (Delta Music 2) by %s'):format(Widgets.basename(file_name), Util.TOOL_NAME) }

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end

  local plan = Timing.with_bpm(Timing.plan_for_speeds(Dm2Scan.tempos(song), 1), options.target_bpm)
  -- Already now, so the song does not show the new document's BPM while importing (the pattern writer sets it again).
  rns.transport.bpm = plan.bpm
  if not plan.exact then
    report('speed combination (rows approximated)')
  end

  ProcessSlicer.step('Playing the song')
  local recording = Dm2Scan.run(song)
  if recording.truncated then
    report('song longer than 1000 positions (cut)')
  end

  -- Notes without period play nothing and need no phrase.
  local triggers, played = {}, {}
  for _, trigger in ipairs(recording.triggers) do
    if trigger.note and trigger.instrument <= song.instrument_count then
      triggers[#triggers + 1] = trigger
      played[trigger.instrument - 1] = true
    end
  end
  TriggerProfiles.share(triggers, { 'slides', 'limits' })
  local usage, trigger_keys = NoteUsage.from_triggers(song, triggers)

  local cache = {}
  local function simulation_of(instrument)
    cache[instrument] = cache[instrument] or Dm2Simulator.run(song, instrument)
    return cache[instrument]
  end
  local variant_phrases, instrument_of =
    Dm2InstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played)

  -- Delta Music 2 has no vibrato in the patterns (the phrases play it), so one line per row is enough.
  if options.lines_per_row > 1 then
    Util.log('Pattern resolution: 1× (Delta Music 2 needs no pattern vibrato)')
  end
  local converter =
    Dm2PatternConverter.new(plan, report, variant_phrases, trigger_keys, instrument_of, recording.initial_speed)
  local summary = PatternWriter.write(recording, converter, plan, 1, recording.initial_speed)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  rns.name = Dm2Import.song_name(file_name)
  return summary
end

return Dm2Import
