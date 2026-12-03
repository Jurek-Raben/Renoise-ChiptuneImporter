-- Import of a SoundMon song (BP SoundMon 1, 2 and 3): the format part of the controller's workflow (see `Controller`).
-- Builds the song inside the process slicer: song setup, timing, song scan, instruments, patterns.

local NoteUsage = require('ahx.note_usage')
local PhraseBuilder = require('ahx.phrase_builder')
local Timing = require('ahx.timing')
local BpScan = require('bp.scan')
local BpSimulator = require('bp.simulator')
local Dm2PatternConverter = require('dm2.pattern_converter')
local BpInstrumentWriter = require('importer.bp_instrument_writer')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local SongSetup = require('importer.song_setup')
local TriggerProfiles = require('importer.trigger_profiles')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local BpImport = {}

BpImport.NAME = 'SoundMon'
BpImport.EXTENSIONS = { 'bp', 'bp2', 'bp3' }

---SoundMon songs keep no name the import uses: the file name without extension.
---@param file_name string
---@return string
function BpImport.song_name(file_name)
  return (Widgets.basename(file_name):gsub('%.[^.]*$', ''))
end

---Header and BPM shown in the options dialog.
---@param song BpSong
---@param file_name string
---@return table info for `OptionsDialog.show`
function BpImport.dialog_info(song, file_name)
  return {
    title = 'Import SoundMon Song',
    subtitle = ('%s (SoundMon %d)'):format(Widgets.basename(file_name), song.version),
    song_bpm = Timing.plan_for_speeds(BpScan.tempos(song), 1).bpm,
    row_name = 'SoundMon row',
    filter = false,
  }
end

---True when the recorded profiles of a trigger are those of the instrument alone (the plain phrase plays it exactly
---for the note's length).
---@param trigger BpTrigger
---@param simulation BpSimulation
---@return boolean
local function plays_like_instrument(trigger, simulation)
  local count = #simulation.frames
  for index = 1, #trigger.periods do
    local frame
    if index <= count or simulation.loop_start then
      frame = simulation.frames[PhraseBuilder.simulated_index(simulation, index)]
    else
      frame = simulation.frames[count]
    end
    if frame.offset ~= trigger.periods[index] or frame.volume ~= trigger.levels[index] then
      return false
    end
  end
  return true
end

---Builds the whole song. Runs inside the process slicer.
---@param song BpSong
---@param file_name string
---@param options AhxImportOptions
---@return table summary
function BpImport.build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import SoundMon Song')

  ProcessSlicer.step('Preparing song', true)
  SongSetup.prepare('BP')
  rns.name = BpImport.song_name(file_name)
  -- Only the file name: the full path is private.
  rns.comments = {
    ('Imported from %s (SoundMon %d) by %s'):format(Widgets.basename(file_name), song.version, Util.TOOL_NAME),
  }

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end

  local plan = Timing.with_bpm(Timing.plan_for_speeds(BpScan.tempos(song), 1), options.target_bpm)
  -- Already now, so the song does not show the new document's BPM while importing (the pattern writer sets it again).
  rns.transport.bpm = plan.bpm
  if not plan.exact then
    report('speed combination (rows approximated)')
  end

  ProcessSlicer.step('Playing the song')
  local recording = BpScan.run(song)
  if recording.truncated then
    report('song longer than 1000 positions (cut)')
  end

  local cache = {}
  local function simulation_of(instrument)
    cache[instrument] = cache[instrument] or BpSimulator.run(song, instrument)
    return cache[instrument]
  end

  -- Notes the instrument plays on its own use the plain phrase; the others keep their recorded profiles.
  local triggers, variants, played = {}, {}, {}
  for _, trigger in ipairs(recording.triggers) do
    if trigger.instrument >= 1 and trigger.instrument <= song.instrument_count then
      triggers[#triggers + 1] = trigger
      played[trigger.instrument] = true
      if plays_like_instrument(trigger, simulation_of(trigger.instrument)) then
        trigger.periods, trigger.levels = nil, nil
      else
        variants[#variants + 1] = trigger
      end
    end
  end
  TriggerProfiles.share(variants, { 'periods', 'levels' })
  local usage, trigger_keys = NoteUsage.from_triggers(song, triggers)

  local variant_phrases, instrument_of =
    BpInstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played)

  -- No pattern vibrato either (the phrases play the recorded pitch), so one line per row is enough.
  local converter =
    Dm2PatternConverter.new(plan, report, variant_phrases, trigger_keys, instrument_of, recording.initial_speed)
  converter.speed_offset = 0
  local summary = PatternWriter.write(recording, converter, plan, 1, recording.initial_speed)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  rns.name = BpImport.song_name(file_name)
  return summary
end

return BpImport
