-- Test: can a pulse width modulation be played as two sawtooth oscillators, the second one inverted and detuned by a
-- pitch envelope (one point per 20 ms frame) in its own modulation set? Answers the open points of a "detuned saws"
-- PWM mode for SID songs:
--   1. Do two note columns of a phrase play at once, with 0Sxx in the second column's sample effect column and volumes
--      without note per column?
--   2. Are envelope times milliseconds with tempo sync off? Does the value hold after the envelope's end?
--   3. Does the pitch follow the envelope finely and smoothly (no zipper noise, no drift of the pulse width)?
--
-- First run (measured in Renoise 3.5.4): 1-3 yes for 1 s envelopes; an instrument took 300+ modulation sets; `length`
-- 3000 was accepted although the definitions say 1000; a forward loop over 800 ms drifted ~0.005 cycles per pass.
-- Second run (this version): do envelopes of 3 s play right (cases 2-4), and which loop end avoids the drift (cases
-- 5-7: loop end 799 / 800 / 801 ms)?
--
-- Not part of the tool. Run it in a new, empty song from the Renoise Scripting Terminal:
--   dofile('/Users/Ju/Workdocs/renoise/AHXImporter/scripts/pwm_detune_test.lua')
-- It appends two instruments ("PWM ref", "PWM test") and one pattern at the end of the sequence, writes into track 1
-- and sets BPM 150 / LPB 4. Every case plays the reference (an ideal pulse with the same pulse width course, rendered
-- into one long sample) and then the test (the phrase with the two sawtooths), 3 s each. Render the pattern to a WAV
-- file to compare the waveforms; the expected courses are printed to the terminal.

local SAMPLE_RATE = 44100
local CYCLE = 64 -- frames per cycle: 689.1 Hz at the base note C-4
local CYCLES = 4 -- the saw samples are 256 frames, so 0Sxx addresses every frame
local AMPLITUDE = 0.4 -- of each sawtooth; their difference (the pulse) stays within ±0.8
local C3, C4 = 36, 48
local OFF = 120
local FRAME_MS = 20 -- one SID frame (50 Hz) = one phrase line
local PHRASE_LPB = 20 -- at 150 BPM: 20 ms per phrase line
local CASE_SECONDS = 3
local CASE_FRAMES = CASE_SECONDS * 1000 / FRAME_MS
local CASE_LINES = CASE_SECONDS * 10 -- pattern lines at 150 BPM / LPB 4 (100 ms each)
local VOLUME_FRAME = 100 -- case 1: both columns drop to half volume (0x40) at 2 s, without note

local rns = renoise.song()

---@param note integer
---@return number Hz
local function hz_of(note)
  return SAMPLE_RATE / CYCLE * 2 ^ ((note - C4) / 12)
end

---@param phase number
---@return number -1..1
local function saw(phase)
  return 2 * (phase % 1) - 1
end

-- Pulse width courses (in cycles, 0..1), one value per frame (0-based) ------------------------------------------------

---Linear sweep with wrap-around: 0.01 cycles per frame (0.5 sweeps per second).
local function linear_course()
  local course = {}
  for frame = 0, CASE_FRAMES do
    course[frame] = (0.5 + 0.01 * frame) % 1
  end
  return course
end

---Ping-pong between 0.2 and 0.8, 0.03 cycles per frame: 20 frames up, 20 down (period 800 ms).
local function ping_pong_course()
  local course = {}
  for frame = 0, CASE_FRAMES do
    local position = frame % 40
    course[frame] = position < 20 and 0.2 + 0.03 * position or 0.8 - 0.03 * (position - 20)
  end
  return course
end

---Several speeds in a row, as in Reyn Ouwehand - Fun Fun (steps in 1/4096): 4 × 160, 4 × 96, 12 × 240, 16 × -240,
---14 × 240, then held from 1 s on (no detune).
local function speeds_course()
  local steps = {}
  local function add(count, step)
    for _ = 1, count do
      steps[#steps + 1] = step / 4096
    end
  end
  add(4, 160)
  add(4, 96)
  add(12, 240)
  add(16, -240)
  add(14, 240)
  local course = { [0] = 0.3 }
  for frame = 1, CASE_FRAMES do
    course[frame] = (course[frame - 1] + (steps[frame] or 0)) % 1
  end
  return course
end

---The pulse width change of a frame, wrapped to -0.5..0.5 cycles.
local function step_of(course, frame)
  local step = (course[frame + 1] - course[frame]) % 1
  return step >= 0.5 and step - 1 or step
end

-- Samples ------------------------------------------------------------------------------------------------------------

---@param sample renoise.Sample
---@param name string
---@param frames integer
---@param value_at fun(index: integer): number 0-based frame
---@param base_note integer
---@param only_velocity_zero boolean
local function make_sample(sample, name, frames, value_at, base_note, only_velocity_zero)
  local buffer = sample.sample_buffer
  buffer:create_sample_data(SAMPLE_RATE, 32, 1, frames)
  buffer:prepare_sample_data_changes(false)
  for index = 0, frames - 1 do
    buffer:set_sample_data(1, index + 1, value_at(index))
  end
  buffer:finalize_sample_data_changes()
  sample.name = name
  sample.loop_mode = renoise.Sample.LOOP_MODE_FORWARD
  sample.loop_start = 1
  sample.loop_end = frames
  sample.new_note_action = renoise.Sample.NEW_NOTE_ACTION_NOTE_CUT
  -- Like the importer's default.
  sample.interpolation_mode = renoise.Sample.INTERPOLATE_SINC
  local mapping = sample.sample_mapping
  mapping.base_note = base_note
  mapping.note_range = { 0, 119 }
  mapping.velocity_range = only_velocity_zero and { 0, 0 } or { 0, 127 }
  mapping.map_velocity_to_volume = true
end

---The ideal pulse of a course at a note: the difference of two sawtooths whose phases differ by the pulse width,
---which moves linearly within each frame (what a detune per frame gives).
---@param course table<integer, number>
---@param note integer
---@param volume_drop boolean half volume from VOLUME_FRAME on
---@return fun(index: integer): number
local function reference_wave(course, note, volume_drop)
  local hz = hz_of(note)
  local frame_samples = SAMPLE_RATE * FRAME_MS / 1000
  -- The pulse width unwrapped, so the interpolation within a frame follows the step.
  local unwrapped = { [0] = course[0] }
  for frame = 1, CASE_FRAMES do
    unwrapped[frame] = unwrapped[frame - 1] + step_of(course, frame - 1)
  end
  return function(index)
    local position = index / frame_samples
    local frame = math.min(CASE_FRAMES - 1, math.floor(position))
    local share = position - frame
    local width = unwrapped[frame] + (unwrapped[frame + 1] - unwrapped[frame]) * share
    local phase = index * hz / SAMPLE_RATE
    local value = AMPLITUDE * (saw(phase) - saw(phase - width))
    if volume_drop and frame >= VOLUME_FRAME then
      value = value / 2
    end
    return value
  end
end

-- Modulation ---------------------------------------------------------------------------------------------------------

---@param modulation_set renoise.SampleModulationSet
---@return string
local function envelope_device_path(modulation_set)
  for _, path in ipairs(modulation_set.available_devices) do
    if path:find('Envelope', 1, true) then
      return path
    end
  end
  error('no envelope modulation device available')
end

---Detune of the second sawtooth per frame in cents: its frequency is f1 - (pulse width change per second).
---@return number[] cents per frame (1-based)
---@return number largest absolute value
local function detune_cents(course, note, frames)
  local hz = hz_of(note)
  local cents, largest = {}, 0
  for frame = 0, frames - 1 do
    local hz_change = step_of(course, frame) * 1000 / FRAME_MS
    local value = 1200 * math.log((hz - hz_change) / hz) / math.log(2)
    cents[frame + 1] = value
    largest = math.max(largest, math.abs(value))
  end
  return cents, largest
end

---Adds a modulation set with a pitch envelope (one point per frame) and assigns it to the sample.
---@param instrument renoise.Instrument
---@param sample renoise.Sample
---@param cents number[] per frame
---@param largest number
---@param frames integer envelope points (frames from the start)
---@param loop_end integer|nil forward loop from 1 to this time (ms); the envelope is then this long
---@return string description
local function add_pitch_envelope(instrument, sample, cents, largest, frames, loop_end)
  local index = #instrument.sample_modulation_sets + 1
  instrument:insert_sample_modulation_set_at(index)
  local modulation_set = instrument.sample_modulation_sets[index]
  modulation_set.name = sample.name
  sample.modulation_set_index = index
  -- ASSUMPTION: a bipolar envelope maps 0..1 to -pitch_range..+pitch_range semitones (0.5 = no detune).
  local range = math.max(1, math.ceil(largest / 100))
  modulation_set.pitch_range = range

  local device = modulation_set:insert_device_at(
    envelope_device_path(modulation_set),
    renoise.SampleModulationDevice.TARGET_PITCH,
    1
  )
  device.operator = renoise.SampleModulationDevice.OPERATOR_ADD
  device.bipolar = true
  if device.tempo_sync_switching_allowed then
    device.tempo_synced = false
  end
  device.play_mode = renoise.SampleEnvelopeModulationDevice.PLAYMODE_POINTS

  -- Measured (first run): with tempo sync off, envelope times are milliseconds. ASSUMPTION: lengths above 1000 play.
  local points = {}
  for frame = 1, frames do
    points[#points + 1] = { time = 1 + (frame - 1) * FRAME_MS, value = 0.5 + cents[frame] / (200 * range), scaling = 0 }
  end
  device.length = math.max(6, frames * FRAME_MS, loop_end or 0)
  device.points = points
  if loop_end then
    device.loop_mode = renoise.SampleEnvelopeModulationDevice.LOOP_MODE_FORWARD
    device.loop_start = 1
    device.loop_end = loop_end
  else
    device.loop_mode = renoise.SampleEnvelopeModulationDevice.LOOP_MODE_OFF
  end
  return ('set %d, pitch range %d st, envelope %d points / length %d%s, largest detune %.2f cents'):format(
    index,
    range,
    #points,
    device.length,
    loop_end and (' / loop 1..%d'):format(device.loop_end) or '',
    largest
  )
end

-- Instruments ------------------------------------------------------------------------------------------------------

-- envelope_frames: points of the envelope (default: the whole case); loop_end: forward loop 1..loop_end ms.
local CASES = {
  { name = 'linear', course = linear_course(), note = C3, volume_drop = true, envelope_frames = 50 },
  { name = 'ping-pong', course = ping_pong_course(), note = C3 },
  { name = 'ping-pong C-4', course = ping_pong_course(), note = C4 },
  { name = 'speeds', course = speeds_course(), note = C3 },
  { name = 'loop 799', course = ping_pong_course(), note = C3, envelope_frames = 40, loop_end = 799 },
  { name = 'loop 800', course = ping_pong_course(), note = C3, envelope_frames = 40, loop_end = 800 },
  { name = 'loop 801', course = ping_pong_course(), note = C3, envelope_frames = 40, loop_end = 801 },
}

local ref_number = #rns.instruments + 1
local ref = rns:insert_instrument_at(ref_number)
ref.name = 'PWM ref'

local test_number = ref_number + 1
local test = rns:insert_instrument_at(test_number)
test.name = 'PWM test'
test.phrase_playback_mode = renoise.Instrument.PHRASES_PLAY_KEYMAP
make_sample(test:insert_sample_at(1), 'saw', CYCLE * CYCLES, function(index)
  return AMPLITUDE * saw(index / CYCLE)
end, C4, false)

local descriptions = {}
for number, case in ipairs(CASES) do
  -- The reference of case n is played with note n (C-0 + n): its sample is mapped to that key only, with the key as
  -- base note, so it plays at its recorded pitch.
  local reference = ref:insert_sample_at(number)
  make_sample(
    reference,
    case.name,
    math.floor(SAMPLE_RATE * CASE_SECONDS),
    reference_wave(case.course, case.note, case.volume_drop),
    number,
    false
  )
  reference.sample_mapping.note_range = { number, number }

  local sample = test:insert_sample_at(number + 1)
  make_sample(sample, 'inverted saw ' .. case.name, CYCLE * CYCLES, function(index)
    return -AMPLITUDE * saw(index / CYCLE)
  end, C4, true)
  local cents, largest = detune_cents(case.course, case.note, CASE_FRAMES)
  descriptions[number] =
    add_pitch_envelope(test, sample, cents, largest, case.envelope_frames or CASE_FRAMES, case.loop_end)

  -- The phrase: column 1 the sawtooth, column 2 the inverted one at phase -pulse width (0Sxx in its own sample effect
  -- column; 1/64 cycle resolution).
  local phrase = test:insert_phrase_at(number)
  phrase.name = case.name
  phrase.number_of_lines = CASE_FRAMES
  phrase.lpb = PHRASE_LPB
  phrase.visible_note_columns = 2
  phrase.instrument_column_visible = true
  phrase.volume_column_visible = true
  phrase.sample_effects_column_visible = true
  phrase.visible_effect_columns = 1
  phrase.key_tracking = renoise.InstrumentPhrase.KEY_TRACKING_NONE
  phrase.looping = false
  local first = phrase:line(1)
  first.note_columns[1].note_value = case.note
  first.note_columns[1].instrument_value = 0
  local second = first.note_columns[2]
  second.note_value = case.note
  -- ASSUMPTION: the phrase's instrument column selects the sample (0-based), as in the importer.
  second.instrument_value = number
  local offset = math.floor((1 - case.course[0]) % 1 * CYCLE + 0.5) % CYCLE
  if offset > 0 then
    second.effect_number_string = '0S'
    second.effect_amount_value = offset
  end
  if case.volume_drop then
    local line = phrase:line(VOLUME_FRAME + 1)
    line.note_columns[1].volume_value = 0x40
    line.note_columns[2].volume_value = 0x40
  end
end

-- Pattern ----------------------------------------------------------------------------------------------------------

local sequence_index = #rns.sequencer.pattern_sequence + 1
local pattern_index = rns.sequencer:insert_new_pattern_at(sequence_index)
local pattern = rns.patterns[pattern_index]
pattern:clear()
pattern.name = 'PWM detune test'
pattern.number_of_lines = #CASES * 2 * (CASE_LINES + 2)
local pattern_track = pattern:track(1)

---@param line_index integer 1-based
---@param note integer
---@param instrument integer|nil 1-based
---@param phrase integer|nil
local function put(line_index, note, instrument, phrase)
  local line = pattern_track:line(line_index)
  local column = line.note_columns[1]
  column.note_value = note
  if instrument then
    column.instrument_value = instrument - 1
  end
  if phrase then
    line.effect_columns[1].number_string = '0Z'
    line.effect_columns[1].amount_value = phrase
  end
end

local lines = {}
local line_index = 1
for number in ipairs(CASES) do
  lines[number] = line_index
  put(line_index, number, ref_number)
  put(line_index + CASE_LINES, OFF)
  line_index = line_index + CASE_LINES + 2
  -- The phrase holds absolute pitches (no key tracking): the pattern note does not matter.
  put(line_index, C4, test_number, number)
  put(line_index + CASE_LINES, OFF)
  line_index = line_index + CASE_LINES + 2
end

local track = rns.tracks[1]
track.visible_effect_columns = math.max(1, track.visible_effect_columns)

rns.transport.bpm = 150
rns.transport.lpb = 4

local report = {}
for number, case in ipairs(CASES) do
  local line = 'Case %d %-14s reference at line %02X, test at line %02X (phrase %02X, %s at %.1f Hz)\n'
  report[#report + 1] = line:format(
    number,
    case.name,
    lines[number] - 1,
    lines[number] + CASE_LINES + 1,
    number,
    case.note == C4 and 'C-4' or 'C-3',
    hz_of(case.note)
  ) .. ('       %s'):format(descriptions[number])
end

print(([[
PWM detune test: pattern "PWM detune test" at sequence position %d, instruments %02X "PWM ref" and %02X "PWM test".
Every case: 3 s reference (ideal pulse, one long sample), then 3 s test (phrase: saw + inverted saw, detuned by a
pitch envelope of one point per 20 ms). Render the pattern and compare reference and test of each case.

%s

What to listen and look for:
  - Test sounds like the reference: same sweep speed and course, no zipper noise at the 20 ms points.
  - Case 1 (linear, 0.5 sweeps/s, 1 s envelope): as in the first run (control).
  - Cases 2-4 (3 s envelopes, no loop): the test follows the reference for all 3 s -> envelopes longer than 1 s play.
    Case 4 holds its pulse width from 1 s on.
  - Cases 5-7 (ping-pong over an 800 ms envelope with a forward loop): which loop end keeps the pulse width from
    drifting over 3 s?
]]):format(sequence_index, ref_number - 1, test_number - 1, table.concat(report, '\n')))
