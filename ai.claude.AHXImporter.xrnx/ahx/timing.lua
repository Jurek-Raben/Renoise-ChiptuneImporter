-- Maps AHX speeds (frames per row) to Renoise timing.
--
-- One AHX frame is 1 / (50 · speed multiplier) s. Phrases play one line per frame, and a phrase's line rate depends
-- only on the song BPM (phrase LPB is fixed per phrase). So the BPM stays constant for the whole song and speed
-- changes only change LPB and TPL:
--   phrase LPB = 3000 · speed multiplier / BPM   (one phrase line = one frame)
--   song LPB   = phrase LPB / speed               (one pattern line = one AHX row)
--   TPL        = speed                            (one tick = one frame)
--
-- A target BPM (import option) keeps all of these and only changes the BPM: the song and the instrument modulation get
-- faster or slower together, the pitch stays. Everything that depends on real time uses `Timing.frames_per_second`.
--
-- When the used speeds have no common multiple in range (at 1× the phrase LPB is at most 93 because of the minimum
-- BPM), frames stay exact and rows are approximated. The phrase LPB is then chosen by the rows that are really played,
-- so a rare speed does not detune the main speed (pink - inside: one F07 row, F05 everywhere; a fixed phrase LPB of 24
-- played F05 at 4.8 and F0A at 12 frames, phrase LPB 30 plays them exactly and only F07 at 7.5 frames).

local Sequence = require('ahx.sequence')

local Timing = {}

-- Candidates this close (in frames summed over all played rows) to the smallest error count as equally good.
local TOLERATED_ERROR_FRAMES = 1
local PREFERRED_PHRASE_LPB = 24
local MAX_PHRASE_LPB = 256
local MIN_BPM = 32
local MAX_BPM = 999
local MAX_TPL = 16
local INITIAL_SPEED = 6

Timing.MIN_BPM = MIN_BPM
Timing.MAX_BPM = MAX_BPM

---@param a integer
---@param b integer
---@return integer
local function gcd(a, b)
  while b ~= 0 do
    a, b = b, a % b
  end
  return a
end

---@class AhxTimingPlan
---@field bpm number constant song BPM
---@field phrase_lpb integer
---@field speed_multiplier integer
---@field exact boolean false when some speeds can only be approximated

---Collects all speeds a song can use (the initial speed 6 and every Fxx with xx > 0).
---@param song AhxSong
---@return integer[]
local function used_speeds(song)
  local seen = { [INITIAL_SPEED] = true }
  local speeds = { INITIAL_SPEED }
  for track = 0, song.track_count do
    local steps = song.tracks[track]
    for row = 0, song.track_length - 1 do
      local step = steps[row]
      if step.fx == 0xf and step.fx_param > 0 and not seen[step.fx_param] then
        seen[step.fx_param] = true
        speeds[#speeds + 1] = step.fx_param
      end
    end
  end
  return speeds
end

---Rounded song LPB for a speed.
---@param phrase_lpb integer
---@param speed integer
---@param lines_per_row integer
---@return integer
local function rounded_song_lpb(phrase_lpb, speed, lines_per_row)
  return math.max(1, math.min(255, math.floor(phrase_lpb * lines_per_row / speed + 0.5)))
end

---Counts the rows the main song plays per speed (the last Fxx of a row wins, like in the replayer).
---@param song AhxSong
---@return table<integer, integer> rows by speed
local function played_rows_by_speed(song)
  local rows = {}
  local speed = INITIAL_SPEED
  for _, segment in ipairs(Sequence.build(song, 0).segments) do
    local position = song.positions[segment.position]
    for row = segment.first_row, segment.last_row do
      for channel = 0, 3 do
        local step = song.tracks[position.track[channel]][row]
        if step.fx == 0xf and step.fx_param > 0 then
          speed = step.fx_param
        end
      end
      rows[speed] = (rows[speed] or 0) + 1
    end
  end
  return rows
end

---Timing error of a phrase LPB over the played rows (at 1× pattern resolution; a higher one only rounds finer).
---@param phrase_lpb integer
---@param rows table<integer, integer> rows by speed
---@return number error_frames sum of the absolute row length errors
---@return integer inexact_rows rows that do not get their exact length
local function timing_error(phrase_lpb, rows)
  local error_frames = 0
  local inexact_rows = 0
  for speed, count in pairs(rows) do
    local frames = phrase_lpb / rounded_song_lpb(phrase_lpb, speed, 1)
    if frames ~= speed then
      error_frames = error_frames + math.abs(frames - speed) * count
      inexact_rows = inexact_rows + count
    end
  end
  return error_frames, inexact_rows
end

---Chooses the phrase LPB for speeds without a common multiple in range: the smallest timing error first; among
---candidates within the tolerance the fewest inexact rows, then an integer BPM, then the phrase LPB closest to the
---preferred one.
---@param song AhxSong
---@return AhxTimingPlan
local function approximated_plan(song)
  local multiplier = song.speed_multiplier
  local rows = played_rows_by_speed(song)

  local candidates = {}
  local smallest_error = math.huge
  for phrase_lpb = 1, MAX_PHRASE_LPB do
    local bpm = 3000 * multiplier / phrase_lpb
    if bpm >= MIN_BPM and bpm <= MAX_BPM then
      local error_frames, inexact_rows = timing_error(phrase_lpb, rows)
      smallest_error = math.min(smallest_error, error_frames)
      candidates[#candidates + 1] = {
        phrase_lpb = phrase_lpb,
        bpm = bpm,
        error_frames = error_frames,
        inexact_rows = inexact_rows,
        score = (bpm == math.floor(bpm) and 0 or 1000) + math.abs(phrase_lpb - PREFERRED_PHRASE_LPB),
      }
    end
  end

  local best = nil
  for _, candidate in ipairs(candidates) do
    if candidate.error_frames <= smallest_error + TOLERATED_ERROR_FRAMES then
      if
        not best
        or candidate.inexact_rows < best.inexact_rows
        or (candidate.inexact_rows == best.inexact_rows and candidate.score < best.score)
      then
        best = candidate
      end
    end
  end

  -- ASSUMPTION: transport.bpm accepts fractional values (only used when no integer BPM fits).
  return {
    bpm = best.bpm,
    phrase_lpb = best.phrase_lpb,
    speed_multiplier = multiplier,
    exact = best.inexact_rows == 0,
  }
end

---Chooses BPM and phrase LPB so that every used speed gets an integer song LPB (or the best approximation).
---@param song AhxSong
---@return AhxTimingPlan
function Timing.plan(song)
  local multiplier = song.speed_multiplier
  local common = 1
  for _, speed in ipairs(used_speeds(song)) do
    common = common * speed / gcd(common, speed)
    if common > MAX_PHRASE_LPB then
      break
    end
  end

  local best = nil
  if common <= MAX_PHRASE_LPB then
    for phrase_lpb = common, MAX_PHRASE_LPB, common do
      local bpm = 3000 * multiplier / phrase_lpb
      if bpm >= MIN_BPM and bpm <= MAX_BPM then
        local integer_bpm = bpm == math.floor(bpm)
        local score = (integer_bpm and 0 or 1000) + math.abs(phrase_lpb - PREFERRED_PHRASE_LPB)
        if not best or score < best.score then
          best = { phrase_lpb = phrase_lpb, bpm = bpm, score = score }
        end
      end
    end
  end

  if not best then
    return approximated_plan(song)
  end

  -- ASSUMPTION: transport.bpm accepts fractional values (only used when no integer BPM fits).
  return { bpm = best.bpm, phrase_lpb = best.phrase_lpb, speed_multiplier = multiplier, exact = true }
end

---The plan played at another BPM.
---@param plan AhxTimingPlan
---@param bpm number|nil nil keeps the plan's BPM
---@return AhxTimingPlan
function Timing.with_bpm(plan, bpm)
  if not bpm then
    return plan
  end
  return {
    bpm = bpm,
    phrase_lpb = plan.phrase_lpb,
    speed_multiplier = plan.speed_multiplier,
    exact = plan.exact,
  }
end

---AHX frames per second as played: one phrase line is one frame (50 · speed multiplier at the song's own BPM).
---@param plan AhxTimingPlan
---@return number
function Timing.frames_per_second(plan)
  return plan.bpm * plan.phrase_lpb / 60
end

---Song LPB and TPL for a speed. With `lines_per_row` > 1 one AHX row spans several pattern lines (pattern
---resolution option): LPB is multiplied and TPL divided, so a tick stays one frame when the speed is divisible.
---@param plan AhxTimingPlan
---@param speed integer 1..255
---@param lines_per_row integer|nil 1, 2 or 4 (default 1)
---@return integer lpb
---@return integer tpl
---@return boolean exact
function Timing.for_speed(plan, speed, lines_per_row)
  lines_per_row = lines_per_row or 1
  local lpb = plan.phrase_lpb * lines_per_row / speed
  local rounded_lpb = rounded_song_lpb(plan.phrase_lpb, speed, lines_per_row)
  local tpl = speed / lines_per_row
  local rounded_tpl = math.max(1, math.min(MAX_TPL, math.floor(tpl + 0.5)))
  return rounded_lpb, rounded_tpl, rounded_lpb == lpb and rounded_tpl == tpl
end

Timing.INITIAL_SPEED = INITIAL_SPEED

return Timing
