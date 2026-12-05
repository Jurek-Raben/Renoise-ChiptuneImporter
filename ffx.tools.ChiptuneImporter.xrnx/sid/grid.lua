-- The row grid of a SID song: a SID file has no rows, but its player plays notes on a grid of frames. Extends
-- `findRowGrid` of the WaveTableImporter (src/shared/sid/sidSongAnalysis.ts): the coarsest grid on which at least 90 %
-- of the note starts fall, and the frame the grid starts on.
--
-- Steps: players often play rows of different lengths in a cycle, either to reach a tempo between whole frames
-- (reyn ouwehand - last ninja 3, subtune 6: steps of 3, 3 and 2 frames, rows of 32/3 frames) or as swing (7 and 5
-- frames). The grid is a cycle of up to MAXIMUM_CYCLE_STEPS steps: one step of whole frames when that fits, else the
-- fewest steps of the longest average length. Steps that differ by at most a frame are an even grid of fractional
-- length (notes snap to the steps); others are swing (notes keep their time, the delay column carries the swing).
--
-- Rows: a grid too fine for a pattern row (above MAXIMUM_GRID_TEMPO at 4 rows per beat) groups 2, 4, ... steps into a
-- row (the steps become lines); a coarse even grid gets a shorter row until it reaches MINIMUM_GRID_TEMPO; without a
-- grid 6 frames.
--
-- Meter: 3 or 4 rows per beat, from how the note starts repeat (autocorrelation over the rows at the lags of a beat,
-- half a bar and a bar). Shuffles play on a 6-frame grid with 3 rows per beat (laxity - alibi); taken as 4 rows, the
-- bars and the tempo were wrong.
--
-- The bar phase (`SidGrid.bar_phase`, not in the WaveTableImporter): which row of the grid is the first beat of a bar.
-- Players often start with empty rows or an upbeat, so the bars of the import began a row late (reyn ouwehand -
-- primary star: every bar on lines 1, 17, 33, 49). The first audible note starts the first bar; the scores of the
-- phases only decide for a clear upbeat of at most a beat. Scores alone were misled by anticipated bass notes (started
-- half a beat early and held over the bar line: reyn ouwehand - last ninja remix, subtune 7 got phase 14, an upbeat of
-- 14 rows, instead of 0). A backbeat drum could not decide it either: a kick on beats 1 and 3 looks like a snare on
-- 2 and 4 (same pattern, same timbre).

local SidGrid = {}

local MAXIMUM_ROW_FRAMES = 48
SidGrid.MAXIMUM_ROW_FRAMES = MAXIMUM_ROW_FRAMES
local MINIMUM_STEP_FRAMES = 2
local MAXIMUM_CYCLE_STEPS = 4
local MINIMUM_GRID_SHARE = 0.9
-- A cycle of half the period is taken instead when it holds nearly all starts and clearly more (reyn ouwehand - last
-- ninja 3, subtune 6: 6/5/5 holds 93 %, 3/3/2 all; the rest would only go to the delay column).
local REFINED_GRID_SHARE = 0.98
local REFINED_GRID_GAIN = 0.03
-- Shortest and longest step of a cycle relative to its average step: 3/3/2 (reyn ouwehand - last ninja 3, subtune 6)
-- and swing 7/5 are rows, 5/5/2 is a swing grid plus flams 2 frames after the beat (vincenzo - coco funktro).
local MINIMUM_STEP_SHARE = 0.6
local MAXIMUM_STEP_SHARE = 1.5
-- Tempo range of a row at 4 rows per beat.
local MINIMUM_GRID_TEMPO = 70
local MAXIMUM_GRID_TEMPO = 140
local DEFAULT_ROW_FRAMES = 6
-- Renoise's highest TPL: a step longer than this takes several pattern lines.
local MAXIMUM_LINE_FRAMES = 16
-- Beats per bar (4/4, or 12/8 at 3 rows per beat).
local BAR_BEATS = 4
SidGrid.BAR_BEATS = BAR_BEATS
SidGrid.DEFAULT_ROWS_PER_BEAT = 4
-- 3 rows per beat need this much more periodicity than 4.
local TERNARY_GAIN = 1.2
-- Weight of a note start on a beat of the bar (bar start, half bar, the other beats) and on the subdivisions (eighths
-- at an even number of rows per beat, every row at an odd one); other rows count nothing.
local BEAT_WEIGHTS = { [0] = 4, [1] = 1, [2] = 2, [3] = 1 }
local SUBDIVISION_WEIGHT = 0.25
-- Frequency register below about 220 Hz (PAL clock): bass notes, which mark the bars most.
local BASS_FREQUENCY = 3800
local BASS_WEIGHT = 3
-- Frames after the note start in which its loudness is measured (in rows).
local LOUDNESS_ROWS = 2
-- Lengths above a bar count as a bar.
local MAXIMUM_LENGTH_BARS = 1
-- An upbeat (the bars start after the first audible note) is taken when it is at most a beat long and its phase scores
-- at least UPBEAT_GAIN times the phase of the first note.
local UPBEAT_GAIN = 2

---@class SidRowGrid
---@field steps integer[] frames of the steps of one cycle ({ 6 } for an even grid of whole frames)
---@field lines_per_row integer steps per pattern row
---@field offset number 0-based frame of the first step (below zero for an upbeat before the song start)
---@field rows_per_beat integer
---@field frame_rate number

---@param grid SidRowGrid
---@return integer
local function cycle_frames(grid)
  local frames = 0
  for _, step in ipairs(grid.steps) do
    frames = frames + step
  end
  return frames
end

---Average frames of a step.
---@param grid SidRowGrid
---@return number
function SidGrid.step_frames(grid)
  return cycle_frames(grid) / #grid.steps
end

---Average frames of a row.
---@param grid SidRowGrid
---@return number
function SidGrid.row_frames(grid)
  return grid.lines_per_row * SidGrid.step_frames(grid)
end

---Frames of a beat (may be fractional).
---@param grid SidRowGrid
---@return number
function SidGrid.beat_frames(grid)
  return grid.rows_per_beat * SidGrid.row_frames(grid)
end

---Rows of a bar.
---@param grid SidRowGrid
---@return integer
function SidGrid.bar_rows(grid)
  return BAR_BEATS * grid.rows_per_beat
end

---Tempo of the grid in BPM.
---@param grid SidRowGrid
---@return number
function SidGrid.tempo(grid)
  return grid.frame_rate * 60 / SidGrid.beat_frames(grid)
end

---True when the steps differ by at most a frame: a grid of fractional length rather than swing.
---@param grid SidRowGrid
---@return boolean
function SidGrid.is_even(grid)
  local low, high = math.huge, 0
  for _, step in ipairs(grid.steps) do
    low, high = math.min(low, step), math.max(high, step)
  end
  return high - low <= 1
end

---An even grid of whole frames (the row length set in the options dialog).
---@param row_frames integer
---@param offset number
---@param rows_per_beat integer
---@param frame_rate number
---@return SidRowGrid
function SidGrid.even(row_frames, offset, rows_per_beat, frame_rate)
  return {
    steps = { row_frames },
    lines_per_row = 1,
    offset = offset % row_frames,
    rows_per_beat = rows_per_beat,
    frame_rate = frame_rate,
  }
end

---@param grid SidRowGrid
---@return SidRowGrid
function SidGrid.copy(grid)
  local steps = {}
  for index, step in ipairs(grid.steps) do
    steps[index] = step
  end
  return {
    steps = steps,
    lines_per_row = grid.lines_per_row,
    offset = grid.offset,
    rows_per_beat = grid.rows_per_beat,
    frame_rate = grid.frame_rate,
  }
end

---Text for the options dialog and the log.
---@param grid SidRowGrid
---@return string
function SidGrid.describe(grid)
  local text
  if #grid.steps == 1 and grid.lines_per_row == 1 then
    text = ('%d frames per row'):format(grid.steps[1])
  else
    local steps = {}
    for index, step in ipairs(grid.steps) do
      steps[index] = tostring(step)
    end
    text = ('%.2f frames per row (%s %s'):format(
      SidGrid.row_frames(grid),
      SidGrid.is_even(grid) and 'steps' or 'swing',
      table.concat(steps, '/')
    )
    if grid.lines_per_row > 1 then
      text = ('%s, %d per row'):format(text, grid.lines_per_row)
    end
    text = text .. ')'
  end
  return ('%s at %.2f Hz = %.4g BPM (%d rows per beat)'):format(
    text,
    grid.frame_rate,
    SidGrid.tempo(grid),
    grid.rows_per_beat
  )
end

---Pattern lines per row and per step: a step longer than MAXIMUM_LINE_FRAMES frames takes several lines (the fewest
---that divide a step of whole frames, else that keep every step within the limit).
---@param grid SidRowGrid
---@return integer lines_per_row
---@return integer lines_per_step
function SidGrid.lines(grid)
  local lines_per_step
  if #grid.steps == 1 then
    local step = grid.steps[1]
    lines_per_step = step
    for lines = 1, step do
      if step % lines == 0 and step / lines <= MAXIMUM_LINE_FRAMES then
        lines_per_step = lines
        break
      end
    end
  else
    local longest = 0
    for _, step in ipairs(grid.steps) do
      longest = math.max(longest, step)
    end
    lines_per_step = math.ceil(longest / MAXIMUM_LINE_FRAMES)
  end
  return grid.lines_per_row * lines_per_step, lines_per_step
end

---Position of a frame on the grid in steps (0 = the first step; fractional inside a step). An even grid snaps to its
---steps (a frame inside a step counts in that step's own length), swing keeps the time (average step length).
---@param grid SidRowGrid
---@param frame number 0-based
---@return number
function SidGrid.step_position(grid, frame)
  local position = frame - grid.offset
  if not SidGrid.is_even(grid) then
    return position / SidGrid.step_frames(grid)
  end
  local cycle = cycle_frames(grid)
  local cycles = math.floor(position / cycle)
  local inside = position - cycles * cycle
  local step_start = 0
  for index, step in ipairs(grid.steps) do
    if inside < step_start + step then
      return cycles * #grid.steps + index - 1 + (inside - step_start) / step
    end
    step_start = step_start + step
  end
  return (cycles + 1) * #grid.steps
end

---Row of a frame, rounded to the nearest row.
---@param grid SidRowGrid
---@param frame number 0-based
---@return integer
function SidGrid.row_of(grid, frame)
  return math.floor(SidGrid.step_position(grid, frame) / grid.lines_per_row + 0.5)
end

---The grid moved by whole rows (negative: earlier).
---@param grid SidRowGrid
---@param rows integer
---@return SidRowGrid
function SidGrid.shift(grid, rows)
  local result = SidGrid.copy(grid)
  local count = rows * grid.lines_per_row
  if not SidGrid.is_even(grid) then
    result.offset = grid.offset + count * SidGrid.step_frames(grid)
    return result
  end
  local length = #grid.steps
  local cycles = math.floor(count / length)
  local rest = count - cycles * length
  local offset = grid.offset + cycles * cycle_frames(grid)
  for index = 1, rest do
    offset = offset + grid.steps[index]
  end
  for index = 1, length do
    result.steps[index] = grid.steps[(index - 1 + rest) % length + 1]
  end
  result.offset = offset
  return result
end

---How well a cycle of `count` steps over `period` frames fits the note starts: the share of starts on the `count`
---most used frames of the period, when those lie roughly evenly (every step between MINIMUM_STEP_SHARE and
---MAXIMUM_STEP_SHARE average steps).
---@param starts integer[] 0-based
---@param period integer
---@param count integer
---@return number share
---@return integer[]|nil steps beginning with the longest step
---@return integer offset 0-based frame of the first step (below the period)
local function cycle_fit(starts, period, count)
  local hits = {}
  for _, start in ipairs(starts) do
    local slot = start % period
    hits[slot] = (hits[slot] or 0) + 1
  end
  local slots = {}
  for slot in pairs(hits) do
    slots[#slots + 1] = slot
  end
  if #slots < count then
    return 0, nil, 0
  end
  table.sort(slots, function(a, b)
    if hits[a] ~= hits[b] then
      return hits[a] > hits[b]
    end
    return a < b
  end)
  local chosen, covered = {}, 0
  for index = 1, count do
    chosen[index] = slots[index]
    covered = covered + hits[slots[index]]
  end
  table.sort(chosen)
  local average = period / count
  local steps, longest = {}, 1
  for index = 1, count do
    local following = chosen[index + 1] or chosen[1] + period
    local step = following - chosen[index]
    if step < average * MINIMUM_STEP_SHARE or step > average * MAXIMUM_STEP_SHARE then
      return 0, nil, 0
    end
    steps[index] = step
    if step > steps[longest] then
      longest = index
    end
  end
  local rotated = {}
  for index = 1, count do
    rotated[index] = steps[(index - 2 + longest) % count + 1]
  end
  return covered / #starts, rotated, chosen[longest]
end

---3 or 4 rows per beat: which repeats more in the note starts (per row, all voices) at the lags of a beat, half a bar
---and a bar. 4 unless 3 is clearly stronger.
---@param notes SidNote[]
---@param grid SidRowGrid
---@return integer
local function meter_of(notes, grid)
  local counts, last = {}, 0
  for _, note in ipairs(notes) do
    local row = SidGrid.row_of(grid, note.start - 1)
    if row >= 0 then
      counts[row] = (counts[row] or 0) + 1
      last = math.max(last, row)
    end
  end
  local function correlation(lag)
    if last <= lag then
      return 0
    end
    local sum = 0
    for row = 0, last - lag do
      sum = sum + (counts[row] or 0) * (counts[row + lag] or 0)
    end
    return sum / (last - lag + 1)
  end
  local function score(rows_per_beat)
    return correlation(rows_per_beat) + correlation(2 * rows_per_beat) + correlation(BAR_BEATS * rows_per_beat)
  end
  if score(3) > score(4) * TERNARY_GAIN then
    return 3
  end
  return 4
end

---The row grid of the note starts (see the top of the file).
---@param notes SidNote[]
---@param frame_rate number
---@return SidRowGrid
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
  local function tempo_at_four(frames)
    return frame_rate * 60 / (frames * SidGrid.DEFAULT_ROWS_PER_BEAT)
  end

  local grid = nil
  if #starts > 0 then
    for count = 1, MAXIMUM_CYCLE_STEPS do
      for period = count * MAXIMUM_ROW_FRAMES, count * MINIMUM_STEP_FRAMES, -1 do
        local share, steps, offset = cycle_fit(starts, period, count)
        if steps and share >= MINIMUM_GRID_SHARE then
          while period % 2 == 0 and period / 2 >= count * MINIMUM_STEP_FRAMES do
            local finer_share, finer_steps, finer_offset = cycle_fit(starts, period / 2, count)
            if not finer_steps or finer_share < REFINED_GRID_SHARE or finer_share < share + REFINED_GRID_GAIN then
              break
            end
            period, share, steps, offset = period / 2, finer_share, finer_steps, finer_offset
          end
          grid = { steps = steps, lines_per_row = 1, offset = offset, frame_rate = frame_rate }
          break
        end
      end
      if grid then
        break
      end
    end
  end

  if not grid then
    local first = math.huge
    for _, start in ipairs(starts) do
      first = math.min(first, start)
    end
    grid = SidGrid.even(
      DEFAULT_ROW_FRAMES,
      first == math.huge and 0 or first,
      SidGrid.DEFAULT_ROWS_PER_BEAT,
      frame_rate
    )
  elseif #grid.steps == 1 then
    -- A coarse grid gets shorter rows while they are slower than MINIMUM_GRID_TEMPO.
    local step = grid.steps[1]
    while tempo_at_four(step) < MINIMUM_GRID_TEMPO and step % 2 == 0 do
      step = step / 2
    end
    grid.steps[1] = step
    grid.offset = grid.offset % step
  end
  -- A fine grid groups steps into rows until the rows are slower than MAXIMUM_GRID_TEMPO.
  while
    tempo_at_four(SidGrid.row_frames(grid)) >= MAXIMUM_GRID_TEMPO
    and tempo_at_four(2 * SidGrid.row_frames(grid)) >= MINIMUM_GRID_TEMPO
  do
    grid.lines_per_row = grid.lines_per_row * 2
  end
  grid.rows_per_beat = meter_of(notes, grid)
  return grid
end

---Weight of a note for the bar phase: loudness (peak of envelope level · master volume shortly after the start) times
---the square root of its length in rows, bass notes more. Frames of other chips (AY, see `AyAnalysis`) bring their
---own `loudness` (0..1) and `bass`.
---@param recording SidRecording
---@param note SidNote
---@param row_frames number
---@param bar_rows integer
---@return number
local function note_weight(recording, note, row_frames, bar_rows)
  local frames = recording.frames[note.voice]
  local loudness = 0
  for frame = note.start, note.start + math.min(note.length, math.ceil(LOUDNESS_ROWS * row_frames)) - 1 do
    local state = frames[frame]
    if state then
      loudness = math.max(loudness, state.loudness or state.level * state.volume / (255 * 15))
    end
  end
  if loudness == 0 then
    return 0
  end
  local start = frames[note.start]
  local bass = start ~= nil
    and (start.bass or ((start.frequency or 0) > 0 and start.frequency < BASS_FREQUENCY))
  local rows = math.max(1, math.min(note.length / row_frames, MAXIMUM_LENGTH_BARS * bar_rows))
  return loudness * math.sqrt(rows) * (bass and BASS_WEIGHT or 1)
end

---Metric weight of a row of the bar.
---@param position integer 0 .. bar rows - 1
---@param rows_per_beat integer
---@return number
local function metric_weight(position, rows_per_beat)
  local beat, inside = math.floor(position / rows_per_beat), position % rows_per_beat
  if inside == 0 then
    return BEAT_WEIGHTS[beat] or 0
  end
  if rows_per_beat % 2 == 0 then
    return inside % (rows_per_beat / 2) == 0 and SUBDIVISION_WEIGHT or 0
  end
  return SUBDIVISION_WEIGHT
end

---The bar phase of a song on its row grid: the row (0 .. bar rows - 1, counted from the grid offset) that is the first
---beat of the bars: the row of the first audible note, unless a phase up to a beat after it scores UPBEAT_GAIN times
---better by how much of the song's weight (see `note_weight`) falls on bar starts, half bars and beats.
---@param recording SidRecording
---@param grid SidRowGrid
---@return integer phase rows
---@return boolean upbeat audible notes start before the first bar (on the rows before the phase or before the grid)
function SidGrid.bar_phase(recording, grid)
  local bar_rows = SidGrid.bar_rows(grid)
  local row_frames = SidGrid.row_frames(grid)
  local scores = {}
  for phase = 0, bar_rows - 1 do
    scores[phase] = 0
  end
  local weighted, first_row = {}, nil
  for _, note in ipairs(recording.notes) do
    local weight = note_weight(recording, note, row_frames, bar_rows)
    if weight > 0 then
      -- The recorder counts frames from 1, the grid from 0.
      local row = SidGrid.row_of(grid, note.start - 1)
      weighted[#weighted + 1] = { row = row, weight = weight }
      first_row = math.min(first_row or row, row)
      if row >= 0 then
        for phase = 0, bar_rows - 1 do
          scores[phase] = scores[phase] + weight * metric_weight((row - phase) % bar_rows, grid.rows_per_beat)
        end
      end
    end
  end

  if not first_row then
    return 0, false
  end
  -- A note just before the grid start (rounded to row -1) still starts the first bar on row 0.
  local start = math.max(0, first_row) % bar_rows
  local best = start
  for rows = 1, grid.rows_per_beat do
    local phase = (start + rows) % bar_rows
    if scores[phase] >= scores[start] * UPBEAT_GAIN and scores[phase] > scores[best] then
      best = phase
    end
  end
  if best == 0 then
    return 0, false
  end
  local upbeat = false
  for _, entry in ipairs(weighted) do
    upbeat = upbeat or entry.row < best
  end
  return best, upbeat
end

return SidGrid
