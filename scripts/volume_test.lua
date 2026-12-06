-- Listening test: how does the pattern volume (note volume and volume values without a note, "aftertouch") combine
-- with the volume column of an instrument phrase? Answers whether SID/AY notes could take their level from the
-- pattern while the phrases carry only sound and pitch.
--
-- Not part of the tool. Run it in a new, empty song from the Renoise Scripting Terminal:
--   dofile('/Users/Ju/Workdocs/renoise/AHXImporter/scripts/volume_test.lua')
-- It appends two instruments ("Vol ref", "Vol test") and one pattern at the end of the sequence, writes into track 1
-- and sets BPM 125 / LPB 4. Every case lasts 16 lines (2 s); the expected outcomes are printed to the terminal.

local CYCLE = 100 -- frames per cycle: 441 Hz at 44.1 kHz on the base note C-4
local NOTE = 48 -- C-4
local LOUD, MEDIUM, QUIET = 0x80, 0x20, 0x08

local rns = renoise.song()

---@param sample renoise.Sample
---@param name string
---@param shape fun(position: number): number one cycle, position 0..1
---@param only_velocity_zero boolean
local function make_sample(sample, name, shape, only_velocity_zero)
  local buffer = sample.sample_buffer
  buffer:create_sample_data(44100, 16, 1, CYCLE)
  buffer:prepare_sample_data_changes(false)
  for i = 1, CYCLE do
    buffer:set_sample_data(1, i, 0.5 * shape((i - 1) / CYCLE))
  end
  buffer:finalize_sample_data_changes()
  sample.name = name
  sample.loop_mode = renoise.Sample.LOOP_MODE_FORWARD
  sample.loop_start = 1
  sample.loop_end = CYCLE
  sample.new_note_action = renoise.Sample.NEW_NOTE_ACTION_NOTE_CUT
  local mapping = sample.sample_mapping
  mapping.base_note = NOTE
  mapping.note_range = { 0, 119 }
  -- Like the importer: extra samples are only reachable through the phrase's instrument column.
  mapping.velocity_range = only_velocity_zero and { 0, 0 } or { 0, 127 }
  mapping.map_velocity_to_volume = true
end

local function square(position)
  return position < 0.5 and 1 or -1
end

local function saw(position)
  return 1 - 2 * position
end

---@param instrument renoise.Instrument
---@param index integer
---@param name string
---@param lines table<integer, { sample: integer|nil, volume: integer|nil }> sample = 0-based instrument column value
---@return renoise.InstrumentPhrase
local function make_phrase(instrument, index, name, lines)
  local phrase = instrument:insert_phrase_at(index)
  phrase.name = name
  phrase.number_of_lines = 16
  phrase.lpb = 4
  phrase.instrument_column_visible = true
  phrase.volume_column_visible = true
  phrase.key_tracking = renoise.InstrumentPhrase.KEY_TRACKING_NONE
  phrase.looping = false
  for line_index, data in pairs(lines) do
    local column = phrase:line(line_index).note_columns[1]
    if data.sample then
      column.note_value = NOTE
      column.instrument_value = data.sample
    end
    if data.volume then
      column.volume_value = data.volume
    end
  end
  return phrase
end

-- Instruments ------------------------------------------------------------------------------------------------------

local ref_number = #rns.instruments + 1
local ref = rns:insert_instrument_at(ref_number)
ref.name = 'Vol ref'
make_sample(ref:insert_sample_at(1), 'square', square, false)

local test_number = ref_number + 1
local test = rns:insert_instrument_at(test_number)
test.name = 'Vol test'
make_sample(test:insert_sample_at(1), 'square', square, false)
make_sample(test:insert_sample_at(2), 'saw', saw, true)
test.phrase_playback_mode = renoise.Instrument.PHRASES_PLAY_KEYMAP
-- Unmapped phrases, selected with 0Zxx like the importer's variant phrases.
make_phrase(test, 1, 'phrase vol 20', { [1] = { sample = 0, volume = MEDIUM } })
make_phrase(test, 2, 'phrase vol 80', { [1] = { sample = 0, volume = LOUD } })
make_phrase(test, 3, 'no vol, switch', { [1] = { sample = 0 }, [9] = { sample = 1 } })
make_phrase(test, 4, 'vol 80, switch vol 80', {
  [1] = { sample = 0, volume = LOUD },
  [9] = { sample = 1, volume = LOUD },
})

-- Pattern ----------------------------------------------------------------------------------------------------------

local sequence_index = #rns.sequencer.pattern_sequence + 1
local pattern_index = rns.sequencer:insert_new_pattern_at(sequence_index)
local pattern = rns.patterns[pattern_index]
pattern:clear()
pattern.name = 'Volume test'
pattern.number_of_lines = 6 * 16
local pattern_track = pattern:track(1)

---@param line_index integer 1-based
---@param cell { note: integer|nil, instrument: integer|nil, volume: integer|nil, phrase: integer|nil }
local function put(line_index, cell)
  local line = pattern_track:line(line_index)
  local column = line.note_columns[1]
  if cell.note then
    column.note_value = cell.note
  end
  if cell.instrument then
    column.instrument_value = cell.instrument - 1
  end
  if cell.volume then
    column.volume_value = cell.volume
  end
  if cell.phrase then
    line.effect_columns[1].number_string = '0Z'
    line.effect_columns[1].amount_value = cell.phrase
  end
end

local OFF = 120

-- Case 0, lines 1-16: reference levels without phrase (loud, medium, quiet).
put(1, { note = NOTE, instrument = ref_number, volume = LOUD })
put(5, { note = NOTE, instrument = ref_number, volume = MEDIUM })
put(9, { note = NOTE, instrument = ref_number, volume = QUIET })
put(13, { note = OFF })

-- Case 1, lines 17-32: pattern 20, phrase 20.
put(17, { note = NOTE, instrument = test_number, volume = MEDIUM, phrase = 1 })
put(31, { note = OFF })

-- Case 2, lines 33-48: pattern 20, phrase 80.
put(33, { note = NOTE, instrument = test_number, volume = MEDIUM, phrase = 2 })
put(47, { note = OFF })

-- Case 3, lines 49-64: pattern 20, phrase without volume, sample switch (square -> saw) after 8 lines.
put(49, { note = NOTE, instrument = test_number, volume = MEDIUM, phrase = 3 })
put(63, { note = OFF })

-- Case 4, lines 65-80: pattern 80, after 4 lines volume 08 without note, phrase without volume, switch after 8 lines.
put(65, { note = NOTE, instrument = test_number, volume = LOUD, phrase = 3 })
put(69, { volume = QUIET })
put(79, { note = OFF })

-- Case 5, lines 81-96: like case 4, but the phrase writes volume 80 on both notes.
put(81, { note = NOTE, instrument = test_number, volume = LOUD, phrase = 4 })
put(85, { volume = QUIET })
put(95, { note = OFF })

local track = rns.tracks[1]
track.volume_column_visible = true
track.visible_effect_columns = math.max(1, track.visible_effect_columns)

rns.transport.bpm = 125
rns.transport.lpb = 4

print(([[
Volume test: pattern "Volume test" at sequence position %d, instruments %02X "Vol ref" and %02X "Vol test".
Every case is 2 s. Levels: loud = 80, medium = 20 (-12 dB), quiet = 08 or 05 (about -24 / -28 dB).

Case 0 (lines 00-0F)  reference: loud, medium, quiet. Compare everything with these.
Case 1 (lines 10-1F)  pattern 20, phrase 20:
                        medium -> the phrase volume replaces the pattern volume (or pattern wins)
                        quiet  -> pattern and phrase volume multiply
Case 2 (lines 20-2F)  pattern 20, phrase 80:
                        loud   -> the phrase volume replaces the pattern volume
                        medium -> they multiply (or the pattern wins)
Case 3 (lines 30-3F)  pattern 20, phrase without volume, square -> saw after 1 s:
                        1st half medium -> an empty phrase volume takes the pattern volume; loud -> plays at full
                        2nd half medium -> the pattern volume survives the sample switch; loud -> reset to full
Case 4 (lines 40-4F)  pattern 80, at line 44 volume 08 without note ("aftertouch"), phrase without volume:
                        quiet from 0.5 s -> aftertouch reaches the phrase voice
                        after the switch at 1 s: quiet -> kept for the new note; loud -> reset
Case 5 (lines 50-5F)  like case 4, the phrase writes 80 on both notes:
                        after the switch: quiet -> aftertouch beats the phrase volume; loud -> phrase volume wins
]]):format(sequence_index, ref_number - 1, test_number - 1))
