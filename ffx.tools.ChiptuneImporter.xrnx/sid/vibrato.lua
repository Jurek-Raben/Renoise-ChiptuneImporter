-- Finds a vibrato in the pitches of a recorded note, so the writer can play it as pattern vibrato 0Vxy and give the
-- note's phrase a steady pitch (`SidWriter`, SID and AY). No Renoise API.
--
-- A vibrato here: from the note's first pitch or from a hold after a pitch change (a slide into the note, Last Ninja 3,
-- channel 2), the pitch swings periodically around a center (at least MIN_CROSSINGS crossings of it, periods within
-- PERIOD_TOLERANCE) up to the end of the note, close to a sine (FIT_TOLERANCE; chip vibratos are mostly triangles).
-- Players swing around the note (Dark Fusion, channel C: a delay, then ±0.3..1.7 semitones) or to one side of it
-- (Saboteur 2, channel A: 0, 0, -a, -2a, -a every 5 frames): the center is the middle of the swing, the held pitch has
-- to lie within it. Octave flicks during the vibrato (Dark Fusion: every other frame an octave up) are folded out: the
-- swing is measured against the nearest octave of the held pitch, scaled by 2^-octave (players add a period change, an
-- octave up that is twice as many semitones), and the octaves stay in the phrase. A frame in another octave must swing
-- within the swing of the held pitch's octave (OCTAVE_TOLERANCE): other intervals are no octave flicks (Amaurote,
-- channel B: an arpeggio of a fifth, E / B every other frame, was folded into a 2-frame "vibrato" of 1.5 semitones and
-- lost the arpeggio; its slow detune under the arpeggio stays in the phrase). A swing that turns on every frame
-- (MIN_HALF_PERIOD) is an arpeggio or trill, not a vibrato. Arpeggios and vibratos that stop before the end of the note
-- are not taken; they stay in the phrase.

local SidVibrato = {}

-- Smallest deviation (semitones) that counts as a swing.
local MIN_DEPTH = 0.05
-- Largest peak deviation (semitones): 0Vxy reaches F/8.
local MAX_DEPTH = 15 / 8
-- Crossings of the center needed (3 = one and a half cycles).
local MIN_CROSSINGS = 3
-- Periods may differ from their average by this share (at least a frame).
local PERIOD_TOLERANCE = 0.25
-- Root mean square deviation from the fitted sine, as a share of the depth (a triangle deviates about 0.08, the
-- 5-frame swing of Saboteur 2 about 0.3).
local FIT_TOLERANCE = 0.4
-- The first pitch may lie this far outside the swing (semitones, a fine tune step).
local EDGE_TOLERANCE = 1 / 16
local OCTAVE = 12
-- How far (semitones, folded and scaled) a frame in another octave may lie outside the swing of the held pitch's octave
-- (Amaurote, channel C: its octave flicks swing up to 0.3 further; channel B's fifths lie more than 1.1 outside).
local OCTAVE_TOLERANCE = 0.5
-- Shortest half period (frames) of a vibrato.
local MIN_HALF_PERIOD = 1.5
-- Fewest frames of a vibrato.
local MIN_FRAMES = 6

---@class SidVibratoInfo
---@field start integer 1-based frame of the first crossing of the center: the phrase is steady from here on
---@field rate number cycles per frame
---@field depth number peak deviation from the center in semitones
---@field pitch number the center (the pitch the phrase holds from `start` on)
---@field octaves integer[] octave of every frame from `start` on against the center (folded out of the swing)

---The vibrato of pitches that swing from their first pitch on (see the top of the file), or nil.
---@param pitches number[]
---@return table|nil { start, rate, depth, center (offset from the first pitch), octaves }
local function swing_of(pitches)
  local count = #pitches
  if count < MIN_FRAMES then
    return nil
  end
  local base = pitches[1]
  local octaves, offsets = {}, {}
  for index, pitch in ipairs(pitches) do
    local difference = pitch - base
    local octave = math.floor(difference / OCTAVE + 0.5)
    octaves[index] = octave
    -- In another octave the same period change of the player is a step 2^octave times as far in semitones (Dark
    -- Fusion's octave flicks swing twice as far): scaled back to the first pitch's octave.
    offsets[index] = (difference - octave * OCTAVE) / 2 ^ octave
  end
  local start = nil
  for index = 2, count do
    if math.abs(offsets[index]) > MIN_DEPTH then
      start = index
      break
    end
  end
  if not start then
    return nil
  end

  local high, low = -math.huge, math.huge
  for index = start, count do
    high = math.max(high, offsets[index])
    low = math.min(low, offsets[index])
  end
  local depth = (high - low) / 2
  local center = (high + low) / 2
  if depth < MIN_DEPTH or depth > MAX_DEPTH or low > EDGE_TOLERANCE or high < -EDGE_TOLERANCE then
    return nil
  end
  -- Frames in another octave swing like the held pitch's octave, else the interval is no octave flick.
  local base_low, base_high = math.huge, -math.huge
  for index = start, count do
    if octaves[index] == 0 then
      base_low = math.min(base_low, offsets[index])
      base_high = math.max(base_high, offsets[index])
    end
  end
  for index = start, count do
    if
      octaves[index] ~= 0
      and (offsets[index] < base_low - OCTAVE_TOLERANCE or offsets[index] > base_high + OCTAVE_TOLERANCE)
    then
      return nil
    end
  end

  -- Crossings of the center (between the last frame on one side and the first on the other), from the first pitch on.
  local crossings, first_direction = {}, nil
  local previous_sign, previous_index = 0, nil
  for index = 1, count do
    local deviation = offsets[index] - center
    local sign = (deviation > MIN_DEPTH / 2 and 1) or (deviation < -MIN_DEPTH / 2 and -1) or 0
    if sign ~= 0 then
      if previous_sign ~= 0 and sign ~= previous_sign then
        crossings[#crossings + 1] = (previous_index + index) / 2
        first_direction = first_direction or sign
      end
      previous_sign, previous_index = sign, index
    end
  end
  if #crossings < MIN_CROSSINGS then
    return nil
  end
  -- Whole periods (crossing to crossing in the same direction): the halves may differ (Saboteur 2 stays longer at the
  -- top of its swing than at the bottom).
  local half = (crossings[#crossings] - crossings[1]) / (#crossings - 1)
  for index = 3, #crossings do
    local period = crossings[index] - crossings[index - 2]
    if math.abs(period - 2 * half) > math.max(1, PERIOD_TOLERANCE * 2 * half) then
      return nil
    end
  end
  if half < MIN_HALF_PERIOD then
    return nil
  end
  -- The swing lasts to the end of the note.
  if count - crossings[#crossings] > 2 * half + 1 then
    return nil
  end

  -- A sine with the average phase of the crossings (uneven halves shift every other crossing), against the offsets
  -- from the first crossing on.
  local phase = 0
  for index, crossing in ipairs(crossings) do
    phase = phase + crossing - (index - 1) * half
  end
  phase = phase / #crossings
  local first = math.ceil(crossings[1])
  local sum, frames = 0, 0
  for index = first, count do
    local model = first_direction * depth * math.sin(math.pi * (index - phase) / half)
    local difference = offsets[index] - center - model
    sum = sum + difference * difference
    frames = frames + 1
  end
  if frames == 0 or math.sqrt(sum / frames) > FIT_TOLERANCE * depth then
    return nil
  end

  return { start = first, rate = 1 / (2 * half), depth = depth, center = center, octaves = octaves }
end

---The vibrato of a note's pitches, or nil. It may begin after other pitches: SID leads slide into a note and hold it
---before the vibrato (Last Ninja 3, channel 2), so after the note's first pitch every hold that follows a pitch change
---is tried as the vibrato's first pitch.
---@param pitches number[] pitch per frame from the note's first sounding frame to its last one
---@return SidVibratoInfo|nil
function SidVibrato.find(pitches)
  local count = #pitches
  for from = 1, count - MIN_FRAMES + 1 do
    local holds = from == 1
      or (
        math.abs(pitches[from + 1] - pitches[from]) <= MIN_DEPTH
        and math.abs(pitches[from] - pitches[from - 1]) > MIN_DEPTH
      )
    if holds then
      local part = {}
      for index = from, count do
        part[#part + 1] = pitches[index]
      end
      local swing = swing_of(part)
      if swing then
        local octaves = {}
        for index = swing.start, #part do
          octaves[from + index - 1] = swing.octaves[index]
        end
        return {
          start = from + swing.start - 1,
          rate = swing.rate,
          depth = swing.depth,
          pitch = pitches[from] + swing.center,
          octaves = octaves,
        }
      end
    end
  end
  return nil
end

return SidVibrato
