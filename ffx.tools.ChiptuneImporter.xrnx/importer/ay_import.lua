-- Import of an AY song (ZXAYEMUL files: Amstrad CPC and ZX Spectrum 128 songs with their Z80 player): the format part
-- of the controller's workflow (see `Controller`), after the AY conversion of the WaveTableImporter
-- (src/shared/ay). The song runs on the emulated Z80 (`AyRecorder`), its notes and instruments are found from the
-- recorded registers (`AyAnalysis`), and the C64 SID import's row grid (`SidGrid`) and writer (`SidWriter`) turn them
-- into phrases and patterns, with the AY's own samples (`AyWaves`): square, buzzer (the envelope as a waveform) and
-- noise at the rate of its period. The level of every frame goes through the AY's volume table.
--
-- Tempo as for SID (see `SidImport`): the row grid is found before the options dialog from the first ANALYSIS_SECONDS
-- and can be corrected there.

local Tables = require('ahx.tables')
local Timing = require('ahx.timing')
local AyAnalysis = require('ay.analysis')
local AyFile = require('ay.file')
local AyRecorder = require('ay.recorder')
local AyWaves = require('ay.waves')
local SidGrid = require('sid.grid')
local PaulaWriter = require('importer.paula_writer')
local PatternWriter = require('importer.pattern_writer')
local ProcessSlicer = require('importer.process_slicer')
local SidWriter = require('importer.sid_writer')
local SongSetup = require('importer.song_setup')
local Widgets = require('importer.ui.widgets')
local Util = require('importer.util')

local AyImport = {}

AyImport.NAME = 'AY'
AyImport.EXTENSIONS = { 'ay' }

-- Render length of a song whose file gives none.
local DEFAULT_SECONDS = 180
-- Limits of the render length the options dialog offers.
local MIN_RENDER_SECONDS = 10
local MAX_RENDER_SECONDS = 600
-- Played before the options dialog to find the row grid.
local ANALYSIS_SECONDS = 60
-- Renoise's highest phrase LPB.
local MAX_PHRASE_LPB = 256
-- Base note of the samples, see `SampleWriter`.
local BASE_NOTE = 48

local MACHINE_NAMES = { cpc = 'Amstrad CPC', spectrum = 'ZX Spectrum 128', unknown = 'unknown machine' }

---@class AySong
---@field file AyFileData
---@field instrument_count integer set after the import (for the summary)
---@field subsong integer|nil 1-based, set by the import
---@field grids table<integer, SidRowGrid>|nil by subsong
---@field machines table<integer, string>|nil by subsong

---Parses an AY file.
---@param data string
---@return AySong|nil song
---@return string|nil error
function AyImport.parse(data)
  local file, message = AyFile.parse(data)
  if not file then
    return nil, message
  end
  if #file.songs == 0 then
    return nil, 'AY file has no songs'
  end
  return { file = file, instrument_count = 0 }
end

---The start song of the file (1-based).
---@param song AySong
---@return integer
local function start_song(song)
  return math.max(1, math.min(#song.file.songs, song.file.first_song + 1))
end

---The song name: the name of the chosen song in the file, the file name when it is empty; with the song number when the
---file has several.
---@param song AySong
---@param file_name string
---@return string
function AyImport.song_name(song, file_name)
  local subsong = song.subsong or start_song(song)
  local name = song.file.songs[subsong].name
  if name == '' then
    name = Widgets.basename(file_name):gsub('%.[^.]*$', '')
    if #song.file.songs > 1 then
      name = ('%s (%d)'):format(name, subsong)
    end
  end
  return name
end

---The render length of a song: its length in the file, else DEFAULT_SECONDS.
---@param song AySong
---@param subsong integer 1-based
---@return integer
local function song_seconds(song, subsong)
  local frames = song.file.songs[subsong].length_frames
  if frames > 0 then
    local seconds = math.ceil(frames / AyRecorder.FRAME_RATE)
    return math.max(MIN_RENDER_SECONDS, math.min(MAX_RENDER_SECONDS, seconds))
  end
  return DEFAULT_SECONDS
end

---The length the import records: the render length from the dialog, but the song's exact length in the file while
---the dialog shows that length unchanged (rounded up to whole seconds there). The rounding played up to a second of
---the song's repeat, which became an extra pattern with the first lines of the song (Saboteur 2: 7680 frames, 154 s =
---7700 frames, 2 rows more than its 12 patterns).
---@param song AySong
---@param subsong integer 1-based
---@param render_seconds integer|nil from the options dialog
---@return number seconds
local function record_seconds(song, subsong, render_seconds)
  local default = song_seconds(song, subsong)
  if render_seconds and render_seconds ~= default then
    return render_seconds
  end
  local frames = song.file.songs[subsong].length_frames
  local seconds = frames / AyRecorder.FRAME_RATE
  if frames > 0 and seconds >= MIN_RENDER_SECONDS and seconds <= MAX_RENDER_SECONDS then
    return seconds
  end
  return default
end

---Plays a song and finds its notes and instruments.
---@param song AySong
---@param subsong integer 1-based
---@param seconds number
---@param step fun(message: string|nil)|nil
---@return AyRecording
local function record(song, subsong, seconds, step)
  local raw = AyRecorder.run(song.file, subsong - 1, seconds, step)
  return AyAnalysis.analyze(raw, step)
end

---The row grid of a song (played for ANALYSIS_SECONDS; remembered per song). Inside the process slicer it yields now
---and then.
---@param song AySong
---@param subsong integer 1-based
---@return SidRowGrid
function AyImport.analyze(song, subsong)
  song.grids = song.grids or {}
  song.machines = song.machines or {}
  local grid = song.grids[subsong]
  if not grid then
    local recording = record(song, subsong, math.min(ANALYSIS_SECONDS, song_seconds(song, subsong)), function(message)
      ProcessSlicer.step(message or 'Detecting tempo...')
    end)
    grid = SidGrid.find(recording.notes, recording.frame_rate)
    song.grids[subsong] = grid
    song.machines[subsong] = recording.machine
    Util.log(
      'AY song %d (%s): row grid %s from frame %g',
      subsong,
      recording.machine,
      SidGrid.describe(grid),
      grid.offset
    )
  end
  return grid
end

---Finds the row grid of a song with a small progress dialog, sliced so Renoise stays responsive; calls `done(grid)`
---when it is known (at once when it was found before), `done(nil, error)` when it failed or was cancelled.
---@param song AySong
---@param subsong integer 1-based
---@param done fun(grid: table|nil, failure: any)
function AyImport.analyze_async(song, subsong, done)
  if song.grids and song.grids[subsong] then
    done(song.grids[subsong])
    return
  end
  if ProcessSlicer.is_running() then
    done(nil, 'another process is running')
    return
  end
  ProcessSlicer.run('Detecting tempo', true, AyImport.analyze, function(ok, result)
    if ok then
      done(result)
    else
      done(nil, result)
    end
  end, song, subsong)
end

---Prepares the options dialog: finds the row grid of the start song.
---@param song AySong
---@param done fun(ok: boolean, failure: any)
function AyImport.prepare(song, done)
  AyImport.analyze_async(song, start_song(song), function(grid, failure)
    done(grid ~= nil, failure)
  end)
end

---The timing plan of a row grid (see `SidImport`).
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

---Songs and row grid shown in the options dialog. The grid of the start song was found by `prepare`, that of another
---song is found when it is chosen.
---@param song AySong
---@param file_name string
---@return table info for `OptionsDialog.show`
function AyImport.dialog_info(song, file_name)
  local start = start_song(song)
  local grid = AyImport.analyze(song, start)
  local entry = song.file.songs[start]
  return {
    title = 'Import AY Song',
    subtitle = ('%s – %s / %s (%s)'):format(
      Widgets.basename(file_name),
      entry.name,
      song.file.author,
      MACHINE_NAMES[song.machines[start]] or MACHINE_NAMES.unknown
    ),
    song_bpm = SidGrid.tempo(grid),
    row_name = 'row',
    filter = false,
    vibrato_option = true,
    subsongs = { count = #song.file.songs, start = start },
    row_grid = {
      grid = SidGrid.copy(grid),
      maximum = SidGrid.MAXIMUM_ROW_FRAMES,
      tempo = SidGrid.tempo,
      describe = SidGrid.describe,
      row_frames = SidGrid.row_frames,
      even = SidGrid.even,
      copy = SidGrid.copy,
      seconds = song_seconds(song, start),
      min_seconds = MIN_RENDER_SECONDS,
      max_seconds = MAX_RENDER_SECONDS,
      analyze = function(subsong, done)
        AyImport.analyze_async(song, subsong, done)
      end,
    },
  }
end

-- The AY noise buffer, made once.
local noise_buffer = nil

---The AY chip for `SidWriter`: a phrase frame per recorded frame, the sound as sample state, its rate as pitch, the
---level through the volume table as amplitude (the writer splits it into the note's level in the pattern and the
---course in the phrase). The AY has no master volume.
---@type NoteSource
local AY_SOURCE = {
  note_frames = function(recording, note, tuning)
    local sample_rate = Tables.TUNINGS[tuning].sample_rate
    local channel = recording.frames[note.voice]
    local frames, last_pitch = {}, nil
    for offset = 0, math.min(note.length, SidWriter.MAX_NOTE_FRAMES) - 1 do
      local frame = channel[note.start + offset]
      local key = frame.sound
      local pitch = nil
      if key then
        pitch = BASE_NOTE + 12 * math.log(frame.rate / sample_rate) / math.log(2)
      end
      pitch = pitch or last_pitch or BASE_NOTE
      last_pitch = pitch
      frames[#frames + 1] = {
        state = key,
        pitch = math.max(0, math.min(119, pitch)),
        level = key and AyWaves.VOLUME_TABLE[frame.level] or 0,
        restart = offset == 0,
      }
    end
    return frames
  end,
  make_state = function(frame, index)
    if frame.state == 'noise' then
      noise_buffer = noise_buffer or AyWaves.noise()
      return PaulaWriter.noise_state('noise', noise_buffer)
    end
    local state = PaulaWriter.wave_state(index, AyWaves.cycle(frame.state))
    state.key = frame.state
    return state
  end,
  describe = function(state)
    if state.id == 'noise' then
      return AyWaves.describe('noise')
    end
    return AyWaves.describe(state.key)
  end,
  instrument_name = function(recording, number, key)
    return ('AY %02d %s'):format(number, recording.instrument_names[key] or key)
  end,
  label = 'AY',
  vibrato = true,
  slides = true,
}

---Builds the whole song. Runs inside the process slicer.
---@param song AySong
---@param file_name string
---@param options AhxImportOptions
---@return table summary
function AyImport.build_song(song, file_name, options)
  local rns = renoise.song()
  rns:describe_undo('Import AY Song')
  -- The chosen song (1-based), the start song of the file without a choice.
  song.subsong = math.max(1, math.min(#song.file.songs, options.subsong or start_song(song)))
  local entry = song.file.songs[song.subsong]

  ProcessSlicer.step('Preparing song', true)
  -- The AY has three channels.
  SongSetup.prepare('AY', 3)
  rns.name = AyImport.song_name(song, file_name)

  local unsupported = {}
  local function report(name)
    unsupported[name] = (unsupported[name] or 0) + 1
  end

  local seconds = record_seconds(song, song.subsong, options.render_seconds)
  local recording = record(song, song.subsong, seconds, function(message)
    ProcessSlicer.step(message)
  end)
  for name, count in pairs(recording.uses) do
    unsupported[name] = (unsupported[name] or 0) + count
  end
  if recording.machine == 'unknown' then
    report('no AY register writes found')
  end
  Util.log(
    'AY: %s, %d frames at %d Hz, %d notes',
    recording.machine,
    recording.frame_count,
    recording.frame_rate,
    #recording.notes
  )

  -- Only the file name: the full path is private.
  local comments = {
    ('Imported from %s (AY, %s, song %d of %d) by %s'):format(
      Widgets.basename(file_name),
      MACHINE_NAMES[recording.machine] or recording.machine,
      song.subsong,
      #song.file.songs,
      Util.TOOL_NAME
    ),
    ('%s / %s'):format(entry.name, song.file.author),
  }
  if song.file.miscellaneous ~= '' then
    comments[#comments + 1] = song.file.miscellaneous
  end
  rns.comments = comments

  -- The row grid from the dialog (found there, maybe corrected), else found now.
  local grid = AyImport.analyze(song, song.subsong)
  if options.row_grid then
    grid = SidGrid.copy(options.row_grid)
  end
  -- The first pattern line is the first beat of a bar (see `SidImport.build_song`).
  local phase, upbeat = SidGrid.bar_phase(recording, grid)
  if phase > 0 then
    if upbeat then
      grid = SidGrid.shift(grid, phase - SidGrid.bar_rows(grid))
    else
      grid = SidGrid.shift(grid, phase)
    end
    Util.log('AY: bars start on row %d of the grid (%s)', phase, upbeat and 'upbeat kept' or 'rows before left out')
  end
  local plan = Timing.with_bpm(plan_of(grid), options.target_bpm)
  rns.transport.bpm = plan.bpm
  Util.log(
    'AY: %s from frame %g (%g BPM, phrase LPB %d)',
    SidGrid.describe(grid),
    grid.offset,
    plan.bpm,
    plan.phrase_lpb
  )
  if not plan.exact then
    report('phrase timing rounded (rows of fractional length)')
  end

  -- The vibrato detection follows the import option (slides always go into the pattern, `AY_SOURCE.slides`).
  local source = setmetatable({ vibrato = options.pattern_vibrato ~= false }, { __index = AY_SOURCE })
  local played = SidWriter.write_instruments(recording, plan, report, options, source)
  local count = 0
  for _ in ipairs(rns.instruments) do
    count = count + 1
  end
  song.instrument_count = count

  local sequence, converter, lines_per_row = SidWriter.patterns(recording, played, grid, report, source)
  local summary = PatternWriter.write(sequence, converter, plan, lines_per_row, plan.phrase_lpb / grid.rows_per_beat)
  summary.unsupported = unsupported

  rns.selected_instrument_index = 1
  rns.selected_sequence_index = 1
  rns.name = AyImport.song_name(song, file_name)
  return summary
end

return AyImport
