-- Import of a Future Composer song (FC 1.0..1.4): the format part of the controller's workflow (see `Controller`).
-- Builds the song inside the process slicer: song setup, timing, trigger pre-pass, instruments, patterns.

local NoteUsage = require('ahx.note_usage')
local Timing = require('ahx.timing')
local FcParser = require('fc.parser')
local FcPatternConverter = require('fc.pattern_converter')
local FcSequence = require('fc.sequence')
local FcSimulator = require('fc.simulator')
local FcInstrumentWriter = require('importer.fc_instrument_writer')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local SongSetup = require('importer.song_setup')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local FcImport = {}

FcImport.NAME = 'Future Composer'
FcImport.EXTENSIONS = { 'fc', 'fc13', 'fc14', 'fc3', 'fc4', 'smod' }

-- Pattern resolutions the automatic choice tries (see `Resolution` for AHX).
local RESOLUTIONS = { 1, 2, 4 }
local MAX_VIBRATO_X = 15
local MAX_PATTERN_LINES = 512

---@param song FcSong
---@return string
local function version_name(song)
  return song.version == FcParser.VERSION_10 and 'FC 1.0..1.3' or 'FC 1.4'
end

---Future Composer songs have no name: the file name without extension.
---@param file_name string
---@return string
function FcImport.song_name(file_name)
  return (Widgets.basename(file_name):gsub('%.[^.]*$', ''))
end

---Header and BPM shown in the options dialog.
---@param song FcSong
---@param file_name string
---@return table info for `OptionsDialog.show`
function FcImport.dialog_info(song, file_name)
  return {
    title = 'Import Future Composer Song',
    subtitle = ('%s (%s)'):format(Widgets.basename(file_name), version_name(song)),
    song_bpm = Timing.plan_for_speeds(FcSequence.speeds(song), 1).bpm,
    row_name = 'FC row',
    filter = false,
  }
end

---Simulations of the sounds, computed once and shared by the trigger pass, the instruments and the patterns.
---@param song FcSong
---@return fun(sound: integer): FcSimulation
local function simulation_cache(song)
  local cache = {}
  return function(sound)
    local simulation = cache[sound]
    if not simulation then
      simulation = FcSimulator.run(song, sound)
      -- With the vibrato in the loop detection, for phrases that play the vibrato themselves.
      simulation.with_vibrato = FcSimulator.run(song, sound, { vibrato = true })
      cache[sound] = simulation
    end
    return simulation
  end
end

---Builds the whole song. Runs inside the process slicer.
---@param song FcSong
---@param file_name string
---@param options AhxImportOptions
---@return table summary
function FcImport.build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import Future Composer Song')

  ProcessSlicer.step('Preparing song', true)
  SongSetup.prepare('FC')
  rns.name = FcImport.song_name(file_name)
  -- Only the file name: the full path is private.
  rns.comments = {
    ('Imported from %s (%s) by %s'):format(Widgets.basename(file_name), version_name(song), Util.TOOL_NAME),
  }

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end

  local plan = Timing.with_bpm(Timing.plan_for_speeds(FcSequence.speeds(song), 1), options.target_bpm)
  -- Already now, so the song does not show the new document's BPM while importing (the pattern writer sets it again).
  rns.transport.bpm = plan.bpm
  if not plan.exact then
    report('speed combination (rows approximated)')
  end
  local sequence = FcSequence.build(song)
  if sequence.desynchronized then
    report('channels reading the position list out of step (patterns split there)')
  end
  local simulation_of = simulation_cache(song)

  -- Pre-pass over the play order: the triggered notes and following slides decide the phrases.
  local triggers, highest_by_sound = FcPatternConverter.scan_triggers(song, plan, sequence, simulation_of)
  local usage, trigger_keys = NoteUsage.from_triggers(song, triggers)
  local played = {}
  for _, trigger in ipairs(triggers) do
    played[trigger.instrument - 1] = true
  end
  local variant_phrases, baked_vibrato, instrument_of =
    FcInstrumentWriter.write_all(song, plan, report, options, usage, simulation_of, played)

  local lines_per_row = options.lines_per_row
  if lines_per_row == 0 then
    -- Only the pattern vibratos count (baked ones do not depend on the pattern lines).
    local highest_x = 0
    for sound, x in pairs(highest_by_sound) do
      if not baked_vibrato[sound] then
        highest_x = math.max(highest_x, x)
      end
    end
    lines_per_row = RESOLUTIONS[#RESOLUTIONS]
    for _, choice in ipairs(RESOLUTIONS) do
      if math.floor(highest_x / choice + 0.5) <= MAX_VIBRATO_X then
        lines_per_row = choice
        break
      end
    end
    Util.log('Pattern resolution auto: %d× (highest vibrato speed at 1×: %.1f)', lines_per_row, highest_x)
  end
  local longest = 0
  for _, segment in ipairs(sequence.segments) do
    longest = math.max(longest, segment.last_row + 1)
  end
  while lines_per_row > 1 and longest * lines_per_row > MAX_PATTERN_LINES do
    lines_per_row = lines_per_row / 2
    report('pattern resolution reduced (more than 512 lines per pattern)')
  end

  local converter = FcPatternConverter.new(
    song,
    plan,
    report,
    variant_phrases,
    lines_per_row,
    trigger_keys,
    simulation_of,
    sequence.initial_speed
  )
  converter.baked_vibrato = baked_vibrato
  converter.instrument_of = instrument_of
  local summary = PatternWriter.write(sequence, converter, plan, lines_per_row, sequence.initial_speed)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  rns.name = FcImport.song_name(file_name)
  return summary
end

return FcImport
