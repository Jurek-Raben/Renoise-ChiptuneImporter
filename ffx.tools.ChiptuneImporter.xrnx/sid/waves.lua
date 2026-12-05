-- Waveforms of the SID oscillator as one cycle of CYCLE_LENGTH frames (signed 8-bit): triangle, sawtooth, pulse with
-- its width, and the combinations of them (approximated as the AND of the parts, as the chip roughly does). Noise is a
-- buffer of random values, each held for 4 frames: the chip clocks its noise 16 times per oscillator cycle, i.e. every
-- 4 frames of a 64-frame cycle.

local bit = require('bit')

local SidWaves = {}

-- Frames per cycle: the pitch then lies in the Renoise range for the whole SID range (16 Hz .. 4 kHz).
SidWaves.CYCLE_LENGTH = 64
-- Pulse width steps (the 12-bit width is quantized to this many steps of a cycle).
SidWaves.PULSE_STEPS = 64

local NOISE_VALUES = 1024
local NOISE_HOLD = 4

---The waveform bits (0x10 triangle, 0x20 sawtooth, 0x40 pulse) of a control value and the quantized pulse width.
---@param control integer
---@param pulse_width integer 12-bit
---@return string|nil key nil when the voice is silent (no waveform, or the test bit)
function SidWaves.key(control, pulse_width)
  if bit.band(control, 0x08) ~= 0 then
    return nil
  end
  local waves = bit.band(control, 0xf0)
  if waves == 0 then
    return nil
  end
  if bit.band(waves, 0x80) ~= 0 then
    return 'noise'
  end
  local step = 0
  if bit.band(waves, 0x40) ~= 0 then
    step = math.floor(pulse_width * SidWaves.PULSE_STEPS / 4096 + 0.5)
  end
  return ('%02X:%d'):format(waves, step)
end

---One cycle of a waveform key (not noise).
---@param key string
---@return number[] 1-based, signed 8-bit
function SidWaves.cycle(key)
  local waves = tonumber(key:sub(1, 2), 16)
  local step = tonumber(key:sub(4))
  local length = SidWaves.CYCLE_LENGTH
  local cycle = {}
  for index = 0, length - 1 do
    local phase = index / length
    local value = 255
    if bit.band(waves, 0x10) ~= 0 then
      local triangle = phase < 0.5 and phase * 2 or (1 - phase) * 2
      value = bit.band(value, math.floor(triangle * 255 + 0.5))
    end
    if bit.band(waves, 0x20) ~= 0 then
      value = bit.band(value, math.floor(phase * 255 + 0.5))
    end
    if bit.band(waves, 0x40) ~= 0 then
      -- The output is high while the oscillator is at or above the pulse width.
      local high = index >= step * length / SidWaves.PULSE_STEPS
      value = bit.band(value, high and 255 or 0)
    end
    cycle[index + 1] = value - 128
  end
  return cycle
end

---A noise buffer (1-based, signed 8-bit).
---@return number[]
function SidWaves.noise()
  local buffer = {}
  local state = 0x7ffff8
  for _ = 1, NOISE_VALUES do
    -- The chip's 23-bit shift register (taps 22 and 17).
    for _ = 1, 8 do
      local feedback = bit.bxor(bit.rshift(state, 22), bit.rshift(state, 17))
      state = bit.band(bit.lshift(state, 1) + bit.band(feedback, 1), 0x7fffff)
    end
    local value = bit.band(bit.rshift(state, 15), 0xff) - 128
    for _ = 1, NOISE_HOLD do
      buffer[#buffer + 1] = value
    end
  end
  return buffer
end

return SidWaves
