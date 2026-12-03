-- The row grid of a SID song: a SID file has no rows, but its player plays notes on a grid of frames. Port of
-- `findRowGrid` of the WaveTableImporter (src/shared/sid/sidSongAnalysis.ts): the longest row (48 frames down to 2)
-- on which at least 90 % of the note starts fall, and the frame the grid starts on. A song that only plays on a
-- coarse grid gets a shorter row until it reaches 70 BPM at 4 rows per beat; without a grid (swing) 6 frames.
--
-- The bar phase (`SidGrid.bar_phase`, not in the WaveTableImporter): which row of the grid is the first beat of a bar.
-- Players often start with empty rows or an upbeat, so the bars of the import began a row late (reyn ouwehand -
-- primary star: every bar on lines 1, 17, 33, 49).

local SidGrid = {}

local MAXIMUM_ROW_FRAMES = 48
local MINIMUM_GRID_SHARE = 0.9
local MINIMUM_GRID_TEMPO = 70
SidGrid.ROWS_PER_BEAT = 4
local DEFAULT_ROW_FRAMES = 6
SidGrid.MAXIMUM_ROW_FRAMES = MAXIMUM_ROW_FRAMES
-- Rows of a bar (4/4 at 4 rows per beat).
SidGrid.BAR_ROWS = 4 * SidGrid.ROWS_PER_BEAT
-- Weight of a note start by its row in the bar: bar start, half bar, beats, the other eighths, sixteenths.
local METRIC_WEIGHTS = { [0] = 4, [8] = 2, [4] = 1, [12] = 1 }
local EIGHTH_WEIGHT = 0.25
-- Frequency register below about 220 Hz (PAL clock): bass notes, which mark the bars most.
local BASS_FREQUENCY = 3800
local BASS_WEIGHT = 3
-- Frames after the note start in which its loudness is measured (in rows).
local LOUDNESS_ROWS = 2
-- Lengths above a bar count as a bar.
local MAXIMUM_LENGTH_ROWS = 16
-- A phase other than 0 must score this much better than 0 to be taken.
local MINIMUM_PHASE_GAIN = 1.2

---Tempo (BPM at 4 rows per beat) of a row length.
---@param row_frames integer
---@param frame_rate number
---@return number
function SidGrid.tempo(row_frames, frame_rate)
  return frame_rate * 60 / (row_frames * SidGrid.ROWS_PER_BEAT)
end

---@param notes SidNote[]
---@param frame_rate number
---@return integer row_frames
---@return integer offset 0-based frame of the grid (below row_frames)
function SidGrid.find(notes, frame_rate)
  local starts, seen = {}, {}
  for _, note in ipairs(notes) do
    -- The recorder counts frames from 1, the grid from 0.
    local start = note.start - 1
    if not seen[start] then
      seen[start] = true
      starts[#starts + 1] = start
    end
  end
  local function share_of(row_frames)
    local hits = {}
    for index = 0, row_frames - 1 do
      hits[index] = 0
    end
    for _, start in ipairs(starts) do
      local slot = start % row_frames
      hits[slot] = hits[slot] + 1
    end
    local best = 0
    for index = 1, row_frames - 1 do
      if hits[index] > hits[best] then
        best = index
      end
    end
    return hits[best] / math.max(1, #starts), best
  end
  for row_frames = MAXIMUM_ROW_FRAMES, 2, -1 do
    local share, offset = share_of(row_frames)
    if share >= MINIMUM_GRID_SHARE then
      local chosen = row_frames
      while SidGrid.tempo(chosen, frame_rate) < MINIMUM_GRID_TEMPO and chosen % 2 == 0 do
        chosen = chosen / 2
      end
      return chosen, offset % chosen
    end
  end
  local first = math.huge
  for _, start in ipairs(starts) do
    first = math.min(first, start)
  end
  return DEFAULT_ROW_FRAMES, first == math.huge and 0 or first % DEFAULT_ROW_FRAMES
end

---Weight of a note for the bar phase: loudness (peak of envelope level · master volume shortly after the start) times
---the square root of its length in rows, bass notes more.
---@param recording SidRecording
---@param note SidNote
---@param row_frames integer
---@return number
local function note_weight(recording, note, row_frames)
  local frames = recording.frames[note.voice]
  local loudness = 0
  for frame = note.start, note.start + math.min(note.length, LOUDNESS_ROWS * row_frames) - 1 do
    local state = frames[frame]
    if state then
      loudness = math.max(loudness, state.level * state.volume / (255 * 15))
    end
  end
  if loudness == 0 then
    return 0
  end
  local start = frames[note.start]
  local bass = start and start.frequency > 0 and start.frequency < BASS_FREQUENCY
  local rows = math.max(1, math.min(note.length / row_frames, MAXIMUM_LENGTH_ROWS))
  return loudness * math.sqrt(rows) * (bass and BASS_WEIGHT or 1)
end

---The bar phase of a song on its row grid: the row (0 .. BAR_ROWS - 1, counted from the grid offset) that is the first
---beat of the bars, chosen by how much of the song's weight (see `note_weight`) falls on bar starts, half bars and
---beats. 0 unless another phase is clearly better.
---@param recording SidRecording
---@param row_frames integer
---@param offset integer 0-based frame of the grid
---@return integer phase rows
---@return boolean upbeat audible notes start before the first bar (on the rows before the phase or before the grid)
function SidGrid.bar_phase(recording, row_frames, offset)
  local scores = {}
  for phase = 0, SidGrid.BAR_ROWS - 1 do
    scores[phase] = 0
  end
  local weighted = {}
  for _, note in ipairs(recording.notes) do
    local weight = note_weight(recording, note, row_frames)
    if weight > 0 then
      -- The recorder counts frames from 1, the grid from 0.
      local row = math.floor((note.start - 1 - offset) / row_frames + 0.5)
      weighted[#weighted + 1] = { row = row, weight = weight }
      if row >= 0 then
        for phase = 0, SidGrid.BAR_ROWS - 1 do
          local position = (row - phase) % SidGrid.BAR_ROWS
          local metric = METRIC_WEIGHTS[position] or (position % 2 == 0 and EIGHTH_WEIGHT or 0)
          scores[phase] = scores[phase] + weight * metric
        end
      end
    end
  end

  local best = 0
  for phase = 1, SidGrid.BAR_ROWS - 1 do
    if scores[phase] > scores[best] then
      best = phase
    end
  end
  if best == 0 or scores[best] < scores[0] * MINIMUM_PHASE_GAIN then
    return 0, false
  end
  local upbeat = false
  for _, entry in ipairs(weighted) do
    upbeat = upbeat or entry.row < best
  end
  return best, upbeat
end

return SidGrid
