-- Import of a C64 SID song (PSID/RSID): the format part of the controller's workflow (see `Controller`). The song runs
-- on the emulated machine (`SidRecorder`), its notes become phrases and patterns (`SidWriter`). Phase 1: the subtune
-- chosen in the options dialog (the start song by default), for the render length chosen there (MAX_SECONDS by
-- default); filter, ring modulation, sync and further SID chips are reported, not converted.
--
-- Tempo: the row grid of the song is found before the options dialog (`SidGrid`, from the first ANALYSIS_SECONDS) and
-- can be corrected there. A pattern row is a row of the grid: BPM = frame rate · 60 / beat frames (rows per beat · row
-- frames), song LPB = rows per beat · lines per row, TPL = frames per line, phrase LPB = beat frames (one phrase line
-- per frame). Rows of fractional length (cycles of steps, e.g. 11/11/10 frames) round the phrase LPB: the phrases
-- then run up to about 1 % off, the pattern stays exact.

local Timing = require('ahx.timing')
local SidCpu = require('sid.cpu')
local SidGrid = require('sid.grid')
local SidRecorder = require('sid.recorder')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local SidWriter = require('importer.sid_writer')
local SongSetup = require('importer.song_setup')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local SidImport = {}

SidImport.NAME = 'SID'
SidImport.EXTENSIONS = { 'sid', 'psid' }

-- The file does not tell where a song ends; a song that falls silent ends earlier.
local MAX_SECONDS = 180
-- Limits of the render length the options dialog offers.
local MIN_RENDER_SECONDS = 10
local MAX_RENDER_SECONDS = 600
-- Played before the options dialog to find the row grid.
local ANALYSIS_SECONDS = 60

---@class SidSong
---@field data string the file
---@field header SidHeader
---@field instrument_count integer set after the import (for the summary)

---Parses a SID file.
---@param data string
---@return SidSong|nil song
---@return string|nil error
function SidImport.parse(data)
  local header, message = SidCpu.parse_header(data)
  if not header then
    return nil, message
  end
  return { data = data, header = header, instrument_count = 0 }
end

---The song name: the title of the header, the file name when it is empty; with the subtune when the file has several.
---@param song SidSong
---@param file_name string
---@return string
function SidImport.song_name(song, file_name)
  local name = song.header.title
  if name == '' then
    name = Widgets.basename(file_name):gsub('%.[^.]*$', '')
  end
  if song.header.songs > 1 and song.subsong then
    name = ('%s (%d)'):format(name, song.subsong)
  end
  return name
end

---The row grid of a subtune (played for ANALYSIS_SECONDS; remembered per subtune). Inside the process slicer it
---yields now and then.
---@param song SidSong
---@param subsong integer 1-based
---@return SidRowGrid
function SidImport.analyze(song, subsong)
  song.grids = song.grids or {}
  local grid = song.grids[subsong]
  if not grid then
    local recording = SidRecorder.run(song.data, subsong - 1, ANALYSIS_SECONDS, function()
      ProcessSlicer.step('Detecting tempo...')
    end)
    grid = SidGrid.find(recording.notes, recording.frame_rate)
    song.grids[subsong] = grid
    Util.log('SID song %d: row grid %s from frame %g', subsong, SidGrid.describe(grid), grid.offset)
  end
  return grid
end

---Finds the row grid of a subtune with a small progress dialog ("Detecting tempo..."), sliced so Renoise stays
---responsive; calls `done(grid)` when it is known (at once when it was found before), `done(nil, error)` when it failed
---or was cancelled.
---@param song SidSong
---@param subsong integer 1-based
---@param done fun(grid: table|nil, failure: any)
function SidImport.analyze_async(song, subsong, done)
  if song.grids and song.grids[subsong] then
    done(song.grids[subsong])
    return
  end
  if ProcessSlicer.is_running() then
    done(nil, 'another process is running')
    return
  end
  ProcessSlicer.run('Detecting tempo', true, SidImport.analyze, function(ok, result)
    if ok then
      done(result)
    else
      done(nil, result)
    end
  end, song, subsong)
end

---Prepares the options dialog: finds the row grid of the start song.
---@param song SidSong
---@param done fun(ok: boolean, failure: any)
function SidImport.prepare(song, done)
  SidImport.analyze_async(song, math.min(song.header.start_song, song.header.songs), function(grid, failure)
    done(grid ~= nil, failure)
  end)
end

-- Renoise's highest phrase LPB.
local MAX_PHRASE_LPB = 256

---The timing plan of a row grid (see the top of this file).
---@param grid SidRowGrid
---@return AhxTimingPlan
local function plan_of(grid)
  local beat_frames = SidGrid.beat_frames(grid)
  local phrase_lpb = math.max(1, math.min(MAX_PHRASE_LPB, math.floor(beat_frames + 0.5)))
  return {
    bpm = SidGrid.tempo(grid),
    phrase_lpb = phrase_lpb,
    speed_multiplier = grid.frame_rate / 50,
    exact = phrase_lpb == beat_frames,
  }
end

---Header, subtunes and row grid shown in the options dialog. The grid of the start song was found by `prepare`, that of
---another subtune is found when it is chosen.
---@param song SidSong
---@param file_name string
---@return table info for `OptionsDialog.show`
function SidImport.dialog_info(song, file_name)
  local header = song.header
  local start = math.min(header.start_song, header.songs)
  local grid = SidImport.analyze(song, start)
  return {
    title = 'Import SID Song',
    subtitle = ('%s – %s / %s'):format(Widgets.basename(file_name), header.title, header.author),
    song_bpm = SidGrid.tempo(grid),
    row_name = 'row',
    filter = false,
    pwm_detune = true,
    subsongs = { count = header.songs, start = start },
    row_grid = {
      grid = SidGrid.copy(grid),
      maximum = SidGrid.MAXIMUM_ROW_FRAMES,
      tempo = SidGrid.tempo,
      describe = SidGrid.describe,
      row_frames = SidGrid.row_frames,
      even = SidGrid.even,
      copy = SidGrid.copy,
      seconds = MAX_SECONDS,
      min_seconds = MIN_RENDER_SECONDS,
      max_seconds = MAX_RENDER_SECONDS,
      analyze = function(subsong, done)
        SidImport.analyze_async(song, subsong, done)
      end,
    },
  }
end

---Builds the whole song. Runs inside the process slicer.
---@param song SidSong
---@param file_name string
---@param options AhxImportOptions
---@return table summary
function SidImport.build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import SID Song')
  -- The chosen subtune (1-based), the start song of the file without a choice.
  song.subsong = math.max(1, math.min(song.header.songs, options.subsong or song.header.start_song))

  ProcessSlicer.step('Preparing song', true)
  -- The SID has three voices.
  SongSetup.prepare('SID', 3)
  rns.name = SidImport.song_name(song, file_name)
  -- Only the file name: the full path is private.
  rns.comments = {
    ('Imported from %s (%s, song %d of %d) by %s'):format(
      Widgets.basename(file_name),
      song.header.format,
      song.subsong,
      song.header.songs,
      Util.TOOL_NAME
    ),
    ('%s / %s / %s'):format(song.header.title, song.header.author, song.header.released),
  }

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end
  if song.header.sid_count > 1 then
    report('second and third SID chip (not converted)')
  end

  local seconds = options.render_seconds or MAX_SECONDS
  local recording = SidRecorder.run(song.data, song.subsong - 1, seconds, function(message)
    ProcessSlicer.step(message)
  end)
  for name, count in pairs(recording.uses) do
    unsupported[name] = (unsupported[name] or 0) + count
  end
  Util.log('SID: %d frames at %.2f Hz, %d notes', recording.frame_count, recording.frame_rate, #recording.notes)

  -- The row grid from the dialog (found there, maybe corrected), else found now.
  local grid = SidImport.analyze(song, song.subsong)
  if options.row_grid then
    grid = SidGrid.copy(options.row_grid)
  end
  -- The first pattern line is the first beat of a bar: empty rows before it are left out, an upbeat gets empty rows
  -- before it so it ends where the first bar starts.
  local phase, upbeat = SidGrid.bar_phase(recording, grid)
  if phase > 0 then
    if upbeat then
      grid = SidGrid.shift(grid, phase - SidGrid.bar_rows(grid))
    else
      grid = SidGrid.shift(grid, phase)
    end
    Util.log('SID: bars start on row %d of the grid (%s)', phase, upbeat and 'upbeat kept' or 'rows before left out')
  end
  local plan = Timing.with_bpm(plan_of(grid), options.target_bpm)
  rns.transport.bpm = plan.bpm
  Util.log(
    'SID: %s from frame %g (%g BPM, phrase LPB %d)',
    SidGrid.describe(grid),
    grid.offset,
    plan.bpm,
    plan.phrase_lpb
  )
  if not plan.exact then
    report('phrase timing rounded (rows of fractional length)')
  end

  local played = SidWriter.write_instruments(recording, plan, report, options)
  local count = 0
  for _ in ipairs(rns.instruments) do
    count = count + 1
  end
  song.instrument_count = count

  local sequence, converter, lines_per_row = SidWriter.patterns(recording, played, grid, report)
  -- The speed that gives LPB = rows per beat · lines per row and TPL = frames per line (see `Timing.for_speed`).
  local summary = PatternWriter.write(sequence, converter, plan, lines_per_row, plan.phrase_lpb / grid.rows_per_beat)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  rns.name = SidImport.song_name(song, file_name)
  return summary
end

return SidImport
