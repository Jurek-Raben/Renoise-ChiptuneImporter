-- Test: how does an unmapped phrase, selected with 0Zxx, transpose with key tracking "transpose"? Answers whether
-- SID/AY notes that play one sample throughout can share one phrase across pitches (the pattern note sets the pitch).
--
-- Not part of the tool. Run it in a new, empty song from the Renoise Scripting Terminal:
--   dofile('/Users/Ju/Workdocs/renoise/AHXImporter/scripts/transpose_test.lua')
-- It appends two instruments ("Tr ref", "Tr test") and one pattern at the end of the sequence, writes into track 1 and
-- sets BPM 125 / LPB 4. Every case lasts 8 lines (1 s); the expected pitches are printed to the terminal. Render the
-- pattern to a WAV file to have the pitches measured.

local CYCLE = 100 -- frames per cycle: 441 Hz at 44.1 kHz on the base note C-4
local C4, D4, E4, C5 = 48, 50, 52, 60
local OFF = 120

local rns = renoise.song()

---@param sample renoise.Sample
---@param name string
---@param fine_tune integer -127..127 (128 steps per semitone)
---@param only_velocity_zero boolean
local function make_sample(sample, name, fine_tune, only_velocity_zero)
  local buffer = sample.sample_buffer
  buffer:create_sample_data(44100, 16, 1, CYCLE)
  buffer:prepare_sample_data_changes(false)
  for i = 1, CYCLE do
    buffer:set_sample_data(1, i, i <= CYCLE / 2 and 0.5 or -0.5)
  end
  buffer:finalize_sample_data_changes()
  sample.name = name
  sample.loop_mode = renoise.Sample.LOOP_MODE_FORWARD
  sample.loop_start = 1
  sample.loop_end = CYCLE
  sample.new_note_action = renoise.Sample.NEW_NOTE_ACTION_NOTE_CUT
  sample.fine_tune = fine_tune
  -- Like the importer's default.
  sample.interpolation_mode = renoise.Sample.INTERPOLATE_SINC
  local mapping = sample.sample_mapping
  mapping.base_note = C4
  mapping.note_range = { 0, 119 }
  mapping.velocity_range = only_velocity_zero and { 0, 0 } or { 0, 127 }
  mapping.map_velocity_to_volume = true
end

---@param instrument renoise.Instrument
---@param index integer
---@param name string
---@param key_tracking integer renoise.InstrumentPhrase.KEY_TRACKING_*
---@param base_note integer
---@param lines table<integer, { note: integer, sample: integer, glide: boolean|nil }>
local function make_phrase(instrument, index, name, key_tracking, base_note, lines)
  local phrase = instrument:insert_phrase_at(index)
  phrase.name = name
  phrase.number_of_lines = 8
  phrase.lpb = 4
  phrase.instrument_column_visible = true
  phrase.volume_column_visible = true
  phrase.visible_effect_columns = 1
  phrase.key_tracking = key_tracking
  phrase.base_note = base_note
  phrase.looping = false
  for line_index, data in pairs(lines) do
    local line = phrase:line(line_index)
    local column = line.note_columns[1]
    column.note_value = data.note
    column.instrument_value = data.sample
    if data.glide then
      line.effect_columns[1].number_string = '0G'
      line.effect_columns[1].amount_value = 0xff
    end
  end
end

-- Instruments ------------------------------------------------------------------------------------------------------

local ref_number = #rns.instruments + 1
local ref = rns:insert_instrument_at(ref_number)
ref.name = 'Tr ref'
make_sample(ref:insert_sample_at(1), 'square', 0, false)

local test_number = ref_number + 1
local test = rns:insert_instrument_at(test_number)
test.name = 'Tr test'
make_sample(test:insert_sample_at(1), 'square', 0, false)
make_sample(test:insert_sample_at(2), 'square +50 cent', 64, true)
test.phrase_playback_mode = renoise.Instrument.PHRASES_PLAY_KEYMAP
local TRANSPOSE = renoise.InstrumentPhrase.KEY_TRACKING_TRANSPOSE
local NONE = renoise.InstrumentPhrase.KEY_TRACKING_NONE
-- Unmapped phrases, selected with 0Zxx like the importer's phrases.
make_phrase(test, 1, 'transpose, base C-4', TRANSPOSE, C4, { [1] = { note = C4, sample = 0 } })
make_phrase(test, 2, 'transpose, base C-5', TRANSPOSE, C5, { [1] = { note = C4, sample = 0 } })
make_phrase(test, 3, 'transpose, fine tune sample', TRANSPOSE, C4, { [1] = { note = C4, sample = 1 } })
make_phrase(test, 4, 'transpose, glide to D-4', TRANSPOSE, C4, {
  [1] = { note = C4, sample = 0 },
  [5] = { note = D4, sample = 0, glide = true },
})
make_phrase(test, 5, 'no key tracking', NONE, C4, { [1] = { note = C4, sample = 0 } })

-- Pattern ----------------------------------------------------------------------------------------------------------

local sequence_index = #rns.sequencer.pattern_sequence + 1
local pattern_index = rns.sequencer:insert_new_pattern_at(sequence_index)
local pattern = rns.patterns[pattern_index]
pattern:clear()
pattern.name = 'Transpose test'
pattern.number_of_lines = 9 * 8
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

---A note held for 7 lines, then a note-off.
local function case(first_line, note, instrument, phrase)
  put(first_line, note, instrument, phrase)
  put(first_line + 7, OFF)
end

case(1, C4, ref_number) -- 0: reference C-4
case(9, E4, ref_number) -- 1: reference E-4
case(17, E4, test_number, 1) -- 2
case(25, E4, test_number, 2) -- 3
case(33, E4, test_number, 3) -- 4
case(41, E4, test_number, 4) -- 5
case(49, E4, test_number, 5) -- 6
case(57, C5, test_number, 1) -- 7
case(65, C5, ref_number) -- 8: reference C-5 without phrase (aliasing of the plain sample)

local track = rns.tracks[1]
track.visible_effect_columns = math.max(1, track.visible_effect_columns)

rns.transport.bpm = 125
rns.transport.lpb = 4

print(([[
Transpose test: pattern "Transpose test" at sequence position %d, instruments %02X "Tr ref" and %02X "Tr test".
Every case is 1 s (8 lines). Square wave, C-4 = 441.0 Hz.

Case 0 (lines 00-07)  reference C-4: 441.0 Hz
Case 1 (lines 08-0F)  reference E-4: 555.6 Hz
Case 2 (lines 10-17)  E-4, phrase "transpose, base C-4" (phrase note C-4):
                        555.6 -> transposes relative to the phrase's base note
Case 3 (lines 18-1F)  E-4, phrase "transpose, base C-5" (phrase note C-4):
                        277.8 (E-3) -> base_note is used; 555.6 -> base_note ignored (always C-4)
Case 4 (lines 20-27)  E-4, phrase with the +50 cent sample:
                        571.9 -> the sample's fine tune stays under transposition
Case 5 (lines 28-2F)  E-4, phrase with 0GFF glide C-4 -> D-4 after 0.5 s:
                        555.6, then 623.6 (F#4) -> glides within the phrase transpose too
Case 6 (lines 30-37)  E-4, phrase without key tracking (as the importer does now): 441.0 (control)
Case 7 (lines 38-3F)  C-5, phrase "transpose, base C-4": 882.0
Case 8 (lines 40-47)  reference C-5 without phrase: 882.0; sounds like case 7 -> the artifacts are the sample's
                      aliasing, not the transposition
]]):format(sequence_index, ref_number - 1, test_number - 1))
