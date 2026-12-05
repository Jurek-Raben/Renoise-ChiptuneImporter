-- Import workflow: pick or receive a file, parse it (AHX/THX, Future Composer, Delta Music 2, SoundMon, SidMon 1,
-- C64 SID or AY, recognized by the header or the player code), ask for the import options, create a new song and build
-- it sliced with a progress dialog.

local NoteUsage = require('ahx.note_usage')
local Parser = require('ahx.parser')
local PatternConverter = require('ahx.pattern_converter')
local Resolution = require('ahx.resolution')
local Sequence = require('ahx.sequence')
local Timing = require('ahx.timing')
local AyFile = require('ay.file')
local BpReplayer = require('bp.replayer')
local Dm2Replayer = require('dm2.replayer')
local FcParser = require('fc.parser')
local Sd1Replayer = require('sd1.replayer')
local AyImport = require('importer.ay_import')
local BpImport = require('importer.bp_import')
local Dm2Import = require('importer.dm2_import')
local FcImport = require('importer.fc_import')
local Sd1Import = require('importer.sd1_import')
local SidImport = require('importer.sid_import')
local InstrumentWriter = require('importer.instrument_writer')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local SongCreator = require('importer.song_creator')
local SongSetup = require('importer.song_setup')
local OptionsDialog = require('importer.ui.options_dialog')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local Controller = {}

local AHX_EXTENSIONS = { 'ahx', 'thx' }

---@param song AhxSong
---@param file_name string
---@return string
local function song_name(song, file_name)
  local name = song.name:match('^%s*(.-)%s*$')
  if name == '' then
    name = Widgets.basename(file_name):gsub('%.[^.]*$', '')
  end
  return name
end

---Builds the whole song. Runs inside the process slicer.
---@param song AhxSong
---@param file_name string
---@param options AhxImportOptions
---@return table summary
local function build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import AHX Song')

  ProcessSlicer.step('Preparing song', true)
  SongSetup.prepare()
  rns.name = song_name(song, file_name)
  -- Only the file name: the full path is private.
  rns.comments = {
    ('Imported from %s (THX%d) by %s'):format(Widgets.basename(file_name), song.revision, Util.TOOL_NAME),
  }

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end

  local plan = Timing.with_bpm(Timing.plan(song), options.target_bpm)
  -- Already now, so the song does not show the new document's BPM while importing (the pattern writer sets it again).
  rns.transport.bpm = plan.bpm
  if not plan.exact then
    report('speed combination (rows approximated)')
  end
  -- Pre-pass over the play order: the triggered notes, square offsets and following slides decide the phrases.
  local triggers = PatternConverter.scan_triggers(song, plan, Sequence.build(song, 0))
  local usage, trigger_keys = NoteUsage.from_triggers(song, triggers)
  local variant_phrases = InstrumentWriter.write_all(song, plan, report, options, usage)
  local lines_per_row = options.lines_per_row
  if lines_per_row == 0 then
    local highest_x
    lines_per_row, highest_x = Resolution.auto(song, 0)
    Util.log('Pattern resolution auto: %d× (highest vibrato speed at 1×: %.1f)', lines_per_row, highest_x)
  end
  -- A Renoise pattern has at most 512 lines.
  while lines_per_row > 1 and song.track_length * lines_per_row > 512 do
    lines_per_row = lines_per_row / 2
    report('pattern resolution reduced (more than 512 lines per pattern)')
  end
  local summary = PatternWriter.write_song(song, 0, plan, report, variant_phrases, lines_per_row, trigger_keys)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  -- Set again at the end: the song name is the AHX song name (the file name when it is empty).
  rns.name = song_name(song, file_name)
  return summary
end

---@class ImportFormat
---@field name string shown in messages
---@field build_song fun(song: table, file_name: string, options: AhxImportOptions): table
---@field song_name fun(song: table, file_name: string): string
---@field dialog_info fun(song: table, file_name: string): table
---@field prepare (fun(song: table, done: fun(ok: boolean, failure: any)))|nil work before the options dialog

---@type ImportFormat
local AHX_FORMAT = {
  name = 'AHX',
  build_song = build_song,
  song_name = song_name,
  dialog_info = function(song, file_name)
    return {
      title = 'Import AHX Song',
      subtitle = ('%s – %s (THX%d)'):format(Widgets.basename(file_name), song.name, song.revision),
      song_bpm = Timing.plan(song).bpm,
      row_name = 'AHX row',
      filter = true,
    }
  end,
}

---@type ImportFormat
local SID_FORMAT = {
  name = SidImport.NAME,
  build_song = SidImport.build_song,
  song_name = SidImport.song_name,
  dialog_info = SidImport.dialog_info,
  prepare = SidImport.prepare,
}

---@type ImportFormat
local AY_FORMAT = {
  name = AyImport.NAME,
  build_song = AyImport.build_song,
  song_name = AyImport.song_name,
  dialog_info = AyImport.dialog_info,
  prepare = AyImport.prepare,
}

---@type ImportFormat
local SD1_FORMAT = {
  name = Sd1Import.NAME,
  build_song = Sd1Import.build_song,
  song_name = function(_, file_name)
    return Sd1Import.song_name(file_name)
  end,
  dialog_info = Sd1Import.dialog_info,
}

---@type ImportFormat
local BP_FORMAT = {
  name = BpImport.NAME,
  build_song = BpImport.build_song,
  song_name = function(_, file_name)
    return BpImport.song_name(file_name)
  end,
  dialog_info = BpImport.dialog_info,
}

---@type ImportFormat
local DM2_FORMAT = {
  name = Dm2Import.NAME,
  build_song = Dm2Import.build_song,
  song_name = function(_, file_name)
    return Dm2Import.song_name(file_name)
  end,
  dialog_info = Dm2Import.dialog_info,
}

---@type ImportFormat
local FC_FORMAT = {
  name = FcImport.NAME,
  build_song = FcImport.build_song,
  song_name = function(_, file_name)
    return FcImport.song_name(file_name)
  end,
  dialog_info = FcImport.dialog_info,
}

---@param format ImportFormat
---@param song table
---@param file_name string
---@param summary table
local function report(format, song, file_name, summary)
  local lines = {}
  for name, count in pairs(summary.unsupported) do
    lines[#lines + 1] = ('  %s: %dx'):format(name, count)
  end
  table.sort(lines)

  local name = format.song_name(song, file_name)
  Util.log(
    '"%s" (%s): %d instruments, %d patterns, sequence length %d, loop to %s',
    name,
    format.name,
    song.instrument_count,
    summary.patterns,
    summary.sequence_length,
    tostring(summary.loop_to)
  )
  if summary.truncated then
    Util.log('Sequence truncated at the Renoise limit')
  end
  if #lines > 0 then
    Util.log('Not converted yet:\n%s', table.concat(lines, '\n'))
  end

  renoise.app():show_status(
    ('%s import: "%s" – %d instruments, %d patterns%s'):format(
      format.name,
      name,
      song.instrument_count,
      summary.patterns,
      #lines > 0 and ' (some commands not converted yet, see scripting console)' or ''
    )
  )
end

---Reads a file.
---@param file_name string
---@return string|nil data
---@return string|nil error
local function read_file(file_name)
  local file, open_error = io.open(file_name, 'rb')
  if not file then
    return nil, 'Cannot open file: ' .. tostring(open_error)
  end
  local data = file:read('*a')
  file:close()
  return data
end

---Imports an AHX, Future Composer, Delta Music 2, SoundMon, SidMon 1, SID or AY file into a new song.
---@param file_name string
---@return boolean success the file is a valid song and the import was started
function Controller.import_file(file_name)
  if ProcessSlicer.is_running() then
    renoise.app():show_warning('An import is still running.')
    return false
  end

  local data, read_error = read_file(file_name)
  local format, song, parse_error = AHX_FORMAT, nil, read_error
  if data then
    if data:sub(1, 4) == 'PSID' or data:sub(1, 4) == 'RSID' then
      format = SID_FORMAT
      song, parse_error = SidImport.parse(data)
    elseif AyFile.is_ay(data) then
      format = AY_FORMAT
      song, parse_error = AyImport.parse(data)
    elseif FcParser.is_fc(data) then
      format = FC_FORMAT
      song, parse_error = FcParser.parse(data)
    elseif Dm2Replayer.is_dm2(data) then
      format = DM2_FORMAT
      song, parse_error = Dm2Replayer.parse(data)
    elseif BpReplayer.is_bp(data) then
      format = BP_FORMAT
      song, parse_error = BpReplayer.parse(data)
    elseif data:sub(1, 3) ~= 'THX' and Sd1Replayer.is_sd1(data) then
      -- SidMon 1 songs are found by a piece of the player's code anywhere in the file (an AHX song comes first).
      format = SD1_FORMAT
      song, parse_error = Sd1Replayer.parse(data)
    else
      song, parse_error = Parser.parse(data)
    end
  end
  if not song then
    renoise.app():show_error(('%s import failed:\n%s'):format(format.name, tostring(parse_error)))
    return false
  end

  local function show_options()
    OptionsDialog.show(format.dialog_info(song, file_name), function(options)
      Controller.build(format, song, file_name, options)
    end)
  end
  if format.prepare then
    format.prepare(song, function(ok, failure)
      if ok then
        show_options()
      elseif failure == ProcessSlicer.CANCELLED then
        renoise.app():show_status(('%s import cancelled'):format(format.name))
      else
        renoise.app():show_error(('%s import failed:\n%s'):format(format.name, tostring(failure)))
      end
    end)
  else
    show_options()
  end
  return true
end

---Creates the new song and builds it.
---@param format ImportFormat
---@param song table
---@param file_name string
---@param options AhxImportOptions
function Controller.build(format, song, file_name, options)
  SongCreator.create(function()
    -- Song objects die when the document is replaced during the sliced build; stop instead of failing halfway.
    local song_replaced = false
    local new_document_observable = renoise.tool().app_new_document_observable
    local function on_new_document()
      song_replaced = true
      ProcessSlicer.cancel()
    end
    new_document_observable:add_notifier(on_new_document)

    local title = ('Importing "%s"'):format(Widgets.basename(file_name))
    ProcessSlicer.run(title, true, format.build_song, function(ok, result)
      if new_document_observable:has_notifier(on_new_document) then
        new_document_observable:remove_notifier(on_new_document)
      end
      if ok then
        report(format, song, file_name, result)
      elseif song_replaced then
        renoise.app():show_error(
          ('%s import stopped: the song was replaced while importing. Please import again.'):format(format.name)
        )
      elseif result == ProcessSlicer.CANCELLED then
        renoise.app():show_status(('%s import cancelled'):format(format.name))
      else
        renoise.app():show_error(('%s import failed:\n%s'):format(format.name, tostring(result)))
      end
    end, song, file_name, options)
  end)
end

---All file extensions the import hook takes.
---@return string[]
function Controller.extensions()
  local extensions = {}
  for _, extension in ipairs(AHX_EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  for _, extension in ipairs(FcImport.EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  for _, extension in ipairs(Dm2Import.EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  for _, extension in ipairs(BpImport.EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  for _, extension in ipairs(Sd1Import.EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  for _, extension in ipairs(SidImport.EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  for _, extension in ipairs(AyImport.EXTENSIONS) do
    extensions[#extensions + 1] = extension
  end
  return extensions
end

---Asks for an AHX file and imports it.
function Controller.start()
  local file_name = renoise.app():prompt_for_filename_to_read(AHX_EXTENSIONS, 'Import AHX Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

---Asks for a C64 SID file and imports it.
function Controller.start_sid()
  local file_name = renoise.app():prompt_for_filename_to_read(SidImport.EXTENSIONS, 'Import SID Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

---Asks for an AY file (Amstrad CPC, ZX Spectrum) and imports it.
function Controller.start_ay()
  local file_name = renoise.app():prompt_for_filename_to_read(AyImport.EXTENSIONS, 'Import AY Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

---Asks for a SidMon 1 file and imports it.
function Controller.start_sd1()
  local file_name = renoise.app():prompt_for_filename_to_read(Sd1Import.EXTENSIONS, 'Import SidMon 1 Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

---Asks for a SoundMon file and imports it.
function Controller.start_bp()
  local file_name = renoise.app():prompt_for_filename_to_read(BpImport.EXTENSIONS, 'Import SoundMon Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

---Asks for a Delta Music 2 file and imports it.
function Controller.start_dm2()
  local file_name = renoise.app():prompt_for_filename_to_read(Dm2Import.EXTENSIONS, 'Import Delta Music 2 Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

---Asks for a Future Composer file and imports it.
function Controller.start_fc()
  local file_name = renoise.app():prompt_for_filename_to_read(FcImport.EXTENSIONS, 'Import Future Composer Song')
  if file_name ~= '' then
    Controller.import_file(file_name)
  end
end

return Controller
