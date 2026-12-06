-- Writes the pitch envelope of column 2 of a phrase with detuned sawtooths (pulse width modulation of SID songs, see
-- `PhraseBuilder`): a modulation set of the column 2 sample with a bipolar envelope in the pitch domain that holds one
-- point per frame.
--
-- Measured in Renoise 3.5.4 (`scripts/pwm_detune_test.lua`): with tempo sync off the envelope times are milliseconds,
-- a bipolar envelope maps 0..1 to -pitch_range..+pitch_range semitones, the value of the last point holds after the
-- envelope's end, and envelopes longer than 1000 ms play right (3000 ms measured, although the definitions give 1000
-- as the longest). A forward loop drifted (about 0.5 % of a cycle per pass), so the envelope always spans the whole
-- section and never loops.

local Util = require('importer.util')

local DetuneWriter = {}

---@param modulation_set renoise.SampleModulationSet
---@return string|nil
local function envelope_device_path(modulation_set)
  for _, path in ipairs(modulation_set.available_devices) do
    if path:find('Envelope', 1, true) then
      return path
    end
  end
  return nil
end

---@param target renoise.Instrument
---@param sample renoise.Sample column 2 sample
---@param base renoise.Sample|nil column 1 sample at the start of the section (its set is copied)
---@param companion AhxCompanion
---@param frames_per_second number
local function write(target, sample, base, companion, frames_per_second)
  local index = #target.sample_modulation_sets + 1
  target:insert_sample_modulation_set_at(index)
  local modulation_set = target.sample_modulation_sets[index]
  if base and index > 1 then
    modulation_set:copy_from(target.sample_modulation_sets[base.modulation_set_index])
    sample.new_note_action = base.new_note_action
  end
  modulation_set.name = sample.name
  sample.modulation_set_index = index

  local range = math.abs(companion.hold)
  for _, value in ipairs(companion.semitones) do
    range = math.max(range, math.abs(value))
  end
  range = math.max(1, math.ceil(range))
  modulation_set.pitch_range = range

  local path = envelope_device_path(modulation_set)
  if not path then
    error('no envelope modulation device available')
  end
  local device = modulation_set:insert_device_at(path, renoise.SampleModulationDevice.TARGET_PITCH, 1)
  device.operator = renoise.SampleModulationDevice.OPERATOR_ADD
  device.bipolar = true
  if device.tempo_sync_switching_allowed then
    device.tempo_synced = false
  end
  device.play_mode = renoise.SampleEnvelopeModulationDevice.PLAYMODE_POINTS
  device.loop_mode = renoise.SampleEnvelopeModulationDevice.LOOP_MODE_OFF

  local ms_per_frame = 1000 / frames_per_second
  local function time_of(frame)
    return 1 + math.floor((frame - 1) * ms_per_frame + 0.5)
  end
  local function value_of(semitones)
    return math.max(0, math.min(1, 0.5 + semitones / (2 * range)))
  end
  local points = {}
  for frame, semitones in ipairs(companion.semitones) do
    points[#points + 1] = { time = time_of(frame), value = value_of(semitones), scaling = 0 }
  end
  -- After the section the pitch holds without detune (a held last frame keeps its pulse width).
  local frame_count = #companion.semitones
  points[#points + 1] = { time = time_of(frame_count + 1), value = value_of(companion.hold), scaling = 0 }
  -- ASSUMPTION: lengths up to a whole phrase (512 frames, about 10 s) play like the measured 3000 ms.
  device.length = math.max(6, time_of(frame_count + 1))
  device.points = points
end

---Adds the pitch envelope of one column 2 sample; failures are reported instead of stopping the import.
---@param target renoise.Instrument
---@param sample renoise.Sample column 2 sample
---@param base renoise.Sample|nil column 1 sample at the start of the section
---@param companion AhxCompanion
---@param frames_per_second number
---@param report fun(name: string)
function DetuneWriter.write(target, sample, base, companion, frames_per_second, report)
  local ok, message = pcall(write, target, sample, base, companion, frames_per_second)
  if not ok then
    Util.log('%s / %s: pitch envelope not written: %s', target.name, sample.name, tostring(message))
    report('detuned sawtooths (pitch envelope setup failed, see log; pulse width stays fixed)')
  end
end

return DetuneWriter
