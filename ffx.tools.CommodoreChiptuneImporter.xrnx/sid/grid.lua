-- The row grid of a SID song: a SID file has no rows, but its player plays notes on a grid of frames. Port of
-- `findRowGrid` of the WaveTableImporter (src/shared/sid/sidSongAnalysis.ts): the longest row (48 frames down to 2)
-- on which at least 90 % of the note starts fall, and the frame the grid starts on. A song that only plays on a
-- coarse grid gets a shorter row until it reaches 70 BPM at 4 rows per beat; without a grid (swing) 6 frames.

local SidGrid = {}

local MAXIMUM_ROW_FRAMES = 48
local MINIMUM_GRID_SHARE = 0.9
local MINIMUM_GRID_TEMPO = 70
SidGrid.ROWS_PER_BEAT = 4
local DEFAULT_ROW_FRAMES = 6
SidGrid.MAXIMUM_ROW_FRAMES = MAXIMUM_ROW_FRAMES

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

return SidGrid
