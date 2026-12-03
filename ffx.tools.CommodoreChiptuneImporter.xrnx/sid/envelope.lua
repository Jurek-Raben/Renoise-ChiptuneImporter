-- The ADSR envelope of a SID voice, advanced by processor cycles (a frame at a time) instead of per audio sample.
--
-- After the envelope of jsSID (Hermit): a rate counter steps the envelope counter every `period` cycles of the
-- current rate; attack counts up to 255, decay down to the sustain level (sustain · 17) and release down to 0, both
-- through the exponential counter (the slower the lower the level). The periods are those of the chip (rate 0 = 9
-- cycles). Not emulated: the ADSR delay bug and the counter quirks of a gate change within a rate period.

local bit = require('bit')

local SidEnvelope = {}

local PERIODS = { [0] = 9, 32, 63, 95, 149, 220, 267, 313, 392, 977, 1954, 3126, 3907, 11720, 19532, 31251 }

local exp_values = {
  1, 30, 30, 30, 30, 30, 30, 16, 16, 16, 16, 16, 16, 16, 16, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 4, 4, 4, 4, 4, 4,
  4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
  2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
}
-- Exponential counter period per envelope level, 0-based; levels above the listed ones step every tick.
local EXP_TABLE = {}
for level = 0, 255 do
  EXP_TABLE[level] = exp_values[level + 1] or 1
end

---@class SidEnvelopeState
---@field gate boolean
---@field attack boolean
---@field decay boolean decay/sustain phase (false with the gate off: release)
---@field hold_zero boolean
---@field level integer 0..255
---@field rate number cycles not used by a step yet
---@field exp integer exponential counter

---@return SidEnvelopeState
function SidEnvelope.new()
  return { gate = false, attack = false, decay = false, hold_zero = true, level = 0, rate = 0, exp = 0 }
end

---Applies a gate change (the control register's bit 0).
---@param state SidEnvelopeState
---@param gate boolean
function SidEnvelope.set_gate(state, gate)
  if gate == state.gate then
    return
  end
  state.gate = gate
  if gate then
    state.attack = true
    state.decay = true
    state.hold_zero = false
  else
    state.attack = false
    state.decay = false
  end
end

---Advances the envelope by a number of processor cycles.
---@param state SidEnvelopeState
---@param cycles number
---@param attack_decay integer register AD
---@param sustain_release integer register SR
function SidEnvelope.advance(state, cycles, attack_decay, sustain_release)
  state.rate = state.rate + cycles
  local sustain = bit.rshift(sustain_release, 4) * 17
  while true do
    local index
    if state.attack then
      index = bit.rshift(attack_decay, 4)
    elseif state.decay then
      index = bit.band(attack_decay, 0x0f)
    else
      index = bit.band(sustain_release, 0x0f)
    end
    local period = PERIODS[index]
    if state.rate < period then
      return
    end
    if state.attack then
      local ticks = math.floor(state.rate / period)
      local needed = 255 - state.level
      if ticks >= needed then
        state.rate = state.rate - needed * period
        state.level = 255
        state.attack = false
        state.exp = 0
      else
        state.level = state.level + ticks
        state.rate = state.rate - ticks * period
        return
      end
    else
      local floor_level = state.decay and sustain or 0
      if state.hold_zero or state.level <= floor_level then
        state.rate = state.rate % period
        return
      end
      local needed = math.max(1, EXP_TABLE[state.level] - state.exp)
      if state.rate >= needed * period then
        state.rate = state.rate - needed * period
        state.exp = 0
        state.level = state.level - 1
        if state.level <= 0 then
          state.level = 0
          state.hold_zero = true
        end
      else
        local ticks = math.floor(state.rate / period)
        state.exp = state.exp + ticks
        state.rate = state.rate - ticks * period
        return
      end
    end
  end
end

return SidEnvelope
