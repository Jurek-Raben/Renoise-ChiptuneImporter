-- Waveforms of the AY chip as samples: the square of a tone channel, the envelope as a waveform (the "buzzer": a
-- repeating envelope shape heard as a sawtooth or triangle) and the noise.
--
-- Tone and buzzer are one cycle of CYCLE_LENGTH frames (signed 8-bit). The buzzer's steps go through the AY's volume
-- table (the chip outputs the envelope level through it); the WaveTableImporter draws a linear ramp instead. The noise
-- is the output of the AY's 17-bit noise generator, one frame per step of the generator, so it plays at the noise
-- rate (see `AyWaves.rate`).

local bit = require('bit')

local AyWaves = {}

-- Frames per cycle: 32 keeps the whole AY range (15 Hz .. 15 kHz) inside the Renoise notes.
AyWaves.CYCLE_LENGTH = 32

-- A square cycle lasts 16 clocks per tone period step: f = clock / (16 · period).
local TONE_CLOCKS_PER_PERIOD = 16
-- One envelope ramp lasts 256 clocks per period step (16 steps of 16).
local ENVELOPE_CLOCKS_PER_RAMP = 256
-- The noise generator steps once per period of 16 clocks (as the tone does; period 0 counts as 1).
local NOISE_CLOCKS_PER_PERIOD = 16
local ENVELOPE_STEPS = 16
local NOISE_VALUES = 16384

---Output level of the 16 amplitude steps (0..1, index 0..15): the table of Game Music Emu (Ay_Apu), 3 dB per step (see
---aySongAnalysis.ts of the WaveTableImporter).
AyWaves.VOLUME_TABLE = {}
for index, value in ipairs({ 0, 2, 3, 4, 6, 8, 11, 16, 23, 32, 45, 64, 90, 128, 180, 255 }) do
  AyWaves.VOLUME_TABLE[index - 1] = value / 255
end

---Frequency (Hz) of a tone period.
---@param period integer
---@param clock number AY clock
---@return number
function AyWaves.tone_frequency(period, clock)
  if period <= 0 then
    return math.huge
  end
  return clock / (TONE_CLOCKS_PER_PERIOD * period)
end

---Frequency (Hz) of the buzzer: a cycle of a sawtooth is one ramp, of a triangle two.
---@param period integer envelope period (0 counts as 1)
---@param triangle boolean
---@param clock number AY clock
---@return number
function AyWaves.envelope_frequency(period, triangle, clock)
  return clock / (ENVELOPE_CLOCKS_PER_RAMP * math.max(1, period) * (triangle and 2 or 1))
end

---Steps of the noise generator per second.
---@param period integer noise period (0 counts as 1)
---@param clock number AY clock
---@return number
function AyWaves.noise_rate(period, clock)
  return clock / (NOISE_CLOCKS_PER_PERIOD * math.max(1, period))
end

---Sample frames per second a sound plays at: a cycle for tone and buzzer, a generator step for the noise.
---@param sound string 'square', 'saw', 'saw_up', 'triangle' or 'noise'
---@param frequency number Hz (the noise rate for noise)
---@return number
function AyWaves.rate(sound, frequency)
  if sound == 'noise' then
    return frequency
  end
  return frequency * AyWaves.CYCLE_LENGTH
end

---@param level integer 0..15
---@return integer signed 8-bit
local function output(level)
  return math.floor(AyWaves.VOLUME_TABLE[level] * 255 + 0.5) - 128
end

---One cycle of a sound (not noise).
---@param sound string 'square', 'saw' (falling, shape 8), 'saw_up' (rising, shape 12) or 'triangle' (shapes 10, 14)
---@return number[] 1-based, signed 8-bit
function AyWaves.cycle(sound)
  local length = AyWaves.CYCLE_LENGTH
  local cycle = {}
  for index = 0, length - 1 do
    local value
    if sound == 'square' then
      value = index < length / 2 and 127 or -128
    elseif sound == 'triangle' then
      -- Two ramps of 16 steps: up, then down.
      local step = math.floor(index * 2 * ENVELOPE_STEPS / length)
      value = output(step < ENVELOPE_STEPS and step or 2 * ENVELOPE_STEPS - 1 - step)
    else
      local step = math.floor(index * ENVELOPE_STEPS / length)
      value = output(sound == 'saw_up' and step or ENVELOPE_STEPS - 1 - step)
    end
    cycle[index + 1] = value
  end
  return cycle
end

---A noise buffer (1-based, signed 8-bit): the AY's 17-bit noise generator (taps 0 and 3), one frame per step.
---@return number[]
function AyWaves.noise()
  local buffer = {}
  local register = 1
  for index = 1, NOISE_VALUES do
    local feedback = bit.band(bit.bxor(register, bit.rshift(register, 3)), 1)
    register = bit.bor(bit.rshift(register, 1), bit.lshift(feedback, 16))
    buffer[index] = feedback ~= 0 and 127 or -128
  end
  return buffer
end

---Name of a sound for the sample names.
---@param sound string
---@return string
function AyWaves.describe(sound)
  local names = {
    square = 'Square',
    saw = 'Buzzer Saw',
    saw_up = 'Buzzer Saw Up',
    triangle = 'Buzzer Triangle',
    noise = 'Noise',
  }
  return names[sound] or sound
end

return AyWaves
