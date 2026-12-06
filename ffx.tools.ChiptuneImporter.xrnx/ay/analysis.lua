-- Turns the recorded AY registers (see `AyRecorder`) into notes and instruments: a port of aySongAnalysis.ts of the
-- WaveTableImporter. The result has the shape of a `SidRecording` (frames per voice, notes with voice, start, length
-- and instrument), so the row grid (`SidGrid`) and the writer (`SidWriter`) of the C64 SID import take it.
--
-- The AY has no gate bit and no instruments: its player writes pitch, mixer and level of every channel every frame. So
-- notes and instruments are found from the recorded frames:
--
-- - A note starts when its channel starts sounding, when the level jumps up by at least NOTE_LEVEL_JUMP (a swell by one
--   step per frame stays inside the note), when a tone or buzzer turns into noise (a drum on the bass channel, Saboteur
--   2), when the envelope restarts on a channel in envelope mode (unless the player rewrites register 13 nearly every
--   frame, as Amaurote does), or on a legato change: the pitch stays within LEGATO_SPREAD for STABLE_PITCH_FRAMES
--   before and after, and the two pitches lie at least LEGATO_STEP apart (legato bass notes at one level, Saboteur 2).
--   Arpeggios change faster; vibrato and slides never hold a pitch (a vibrato around the middle between two semitones
--   held each rounded semitone for 3 frames and started a note every 3 frames, Zynaps channel C; so did slow slides).
--   Noise turning into a tone stays one note (a drum attack before the tone). A tone turning into noise again within
--   NOISE_ALTERNATION_FRAMES of the last noise frame stays one note too: the drums of Ghosts'n Goblins alternate noise
--   and tone every frame, which started a note every 2 frames and gave a row grid of 2-frame steps.
-- - A rising level starts a note only at the beginning of the rise, and at the frame before it when the level fell into
--   that frame and it already plays another sound or rounded pitch than the frame before: Zynaps attacks with levels 4,
--   8, 12 at the new pitch after a note at 12, which split every note into the 4 at the end of the note before, a note
--   of one frame at 8 and the rest. A decay before the next hit is no such frame (the drums of Saboteur 2 started a
--   frame early in it, and the row grid came out wrong).
-- - Notes that play the same frames (tone, noise or buzzer, the level course within LEVEL_TOLERANCE) and the same
--   pitches are one instrument. Levels count against the note's own peak (unlike the TypeScript analysis): the writer
--   puts every note's level into the pattern (`SidWriter`), so the same envelope at another level is the same
--   instrument (the AY's levels are logarithmic, so a lower copy keeps its steps). Pitches count against the note's
--   own main note, octaves folded: players flick a note an octave up on a
--   beat of their own (Saboteur 2, Amaurote), and a vibrato runs freely too (Amaurote, channel C: about a semitone). So
--   two notes need the same set of pitches, and at most PITCH_MISMATCH_SHARE of their frames may differ by more than
--   PITCH_TOLERANCE; arpeggios of different chords still differ in their sets (Amaurote, channel B).
--
-- A frame plays a square (tone), the noise (also noise mixed with a tone: the AY gates the noise with the square, which
-- is still mainly noise), or the envelope as a waveform (the "buzzer": a repeating envelope shape faster than
-- BUZZER_MINIMUM_HZ, a sawtooth or triangle at the envelope's own pitch). ASSUMPTION: the buzzer ignores a tone mixed
-- in; no test song uses it yet.
--
-- The noise period sets the noise's colour: players tell a kick (dark, periods 23 and 31 in Saboteur 2) from a snare
-- (bright, 7 and 15) by it alone. Here the noise plays at its rate (the period of every frame), and notes are one
-- instrument only when their noise has about the same rate on average (NOISE_OCTAVE_TOLERANCE).
--
-- Differences to the TypeScript analysis: notes keep the frames up to the next note of their channel plus one silent
-- frame (the phrase ends with a note-off), and the recording ends at the last sounding frame.

local bit = require('bit')

local AyWaves = require('ay.waves')

local AyAnalysis = {}

local band, lshift = bit.band, bit.lshift

local CHANNEL_COUNT = 3
local REGISTER_NOISE = 6
local REGISTER_MIXER = 7
local REGISTER_AMPLITUDE = 8
local REGISTER_ENVELOPE_LOW = 11
local REGISTER_ENVELOPE_HIGH = 12
local REGISTER_ENVELOPE_SHAPE = 13
local AMPLITUDE_ENVELOPE = 0x10
local LEVEL_MAXIMUM = 15
-- A tone above this is not heard (period 0 or a few clocks; Cybernoid enables such a tone under its noise).
local HIGHEST_AUDIBLE_HZ = 20000
-- Repeating envelope shapes: 8 and 12 sawtooth (falling, rising), 10 and 14 triangle (two ramps per cycle).
local SAWTOOTH_SHAPES = { [8] = 'saw', [12] = 'saw_up' }
local TRIANGLE_SHAPES = { [10] = true, [14] = true }
-- An envelope faster than this is heard as a tone (the buzzer), not as a volume curve.
local BUZZER_MINIMUM_HZ = 30

-- Noise again within this many frames of the last noise frame stays in the note (see the top of the file).
local NOISE_ALTERNATION_FRAMES = 2
-- Level jump (amplitude steps) that starts a note (see the top of the file).
local NOTE_LEVEL_JUMP = 2
-- Frames a pitch has to hold before and after a legato note change (see the top of the file) ...
local STABLE_PITCH_FRAMES = 3
-- ... the most it may move meanwhile (semitones) ...
local LEGATO_SPREAD = 0.5
-- ... and the least the pitches before and after lie apart (semitones, averages of the frames).
local LEGATO_STEP = 0.75
-- Share of frames with an envelope restart above which a player just rewrites register 13 every frame.
local ENVELOPE_REWRITE_SHARE = 0.9
-- Two notes are one instrument when their levels below their own peaks differ by at most this ...
local LEVEL_TOLERANCE = 1
-- ... and their pitches against their own main notes by at most this (semitones).
local PITCH_TOLERANCE = 0.5
-- Share of the compared pitched frames that may differ (see the top of the file).
local PITCH_MISMATCH_SHARE = 0.5
-- Frames compared between two notes.
local COMPARED_FRAMES = 100
-- Noise rates (octaves) that still count as the same instrument, on the average of a note's noise frames: the 4 steps
-- of Zebra's noise filter that the WaveTableImporter allows, at 25/3 steps per octave. Kick and snare of Saboteur 2 lie
-- about 1.2 octaves apart.
local NOISE_OCTAVE_TOLERANCE = 4 / (25 / 3)
-- Below about 220 Hz (A3): bass notes, which mark the bars most (see `SidGrid.bar_phase`).
local BASS_MIDI = 57
local MIDI_A4 = 69
local FREQUENCY_A4 = 440
local SEMITONES_PER_OCTAVE = 12

-- Names of the sounds in the instrument names.
local SOUND_NAMES = {
  square = 'square',
  noise = 'noise',
  saw = 'buzzer saw',
  saw_up = 'buzzer saw',
  triangle = 'buzzer triangle',
}

---@class AyChannelFrame
---@field sound string|nil 'square', 'noise', 'saw', 'saw_up', 'triangle', or nil when silent
---@field level integer amplitude step 0..15 (the envelope's level in envelope mode, full for the buzzer)
---@field rate number|nil sample frames per second of the sound (see `AyWaves.rate`)
---@field midi number|nil pitch as MIDI note (fractional), nil for noise and silence
---@field noise_octaves number|nil log2 of the noise rate in a noise frame
---@field tone_on boolean
---@field noise_on boolean
---@field buzzer boolean
---@field loudness number 0..1 (for `SidGrid.bar_phase`)
---@field bass boolean (for `SidGrid.bar_phase`)

---@class AyNote
---@field voice integer 1..3
---@field start integer 1-based first frame
---@field length integer frames of the phrase (up to the next note of the channel)
---@field sound_end integer one past the last sounding frame
---@field instrument string instrument key

---@class AyRecording
---@field frames AyChannelFrame[][] frames[voice][frame]
---@field notes AyNote[] in order of their start
---@field frame_count integer
---@field frame_rate number
---@field uses table<string, integer> what the conversion does not take
---@field instrument_names table<string, string> by instrument key
---@field machine string
---@field ay_clock number

---@param frequency number
---@return number
local function midi_of_frequency(frequency)
  return MIDI_A4 + SEMITONES_PER_OCTAVE * math.log(frequency / FREQUENCY_A4) / math.log(2)
end

---@param value number
---@return integer
local function round(value)
  return math.floor(value + 0.5)
end

---What a channel plays in a frame.
---@param frame AyFrame
---@param channel integer 0-based
---@param clock number AY clock
---@return AyChannelFrame
function AyAnalysis.channel_frame(frame, channel, clock)
  local registers = frame.registers
  local tone_period = registers[channel * 2] + registers[channel * 2 + 1] * 256
  local tone_frequency = AyWaves.tone_frequency(tone_period, clock)
  local tone_on = band(registers[REGISTER_MIXER], lshift(1, channel)) == 0 and tone_frequency <= HIGHEST_AUDIBLE_HZ
  local noise_on = band(registers[REGISTER_MIXER], lshift(8, channel)) == 0
  local amplitude = registers[REGISTER_AMPLITUDE + channel]
  local envelope_mode = band(amplitude, AMPLITUDE_ENVELOPE) ~= 0
  local shape = registers[REGISTER_ENVELOPE_SHAPE]
  local triangle = TRIANGLE_SHAPES[shape] == true
  local envelope_frequency = AyWaves.envelope_frequency(
    registers[REGISTER_ENVELOPE_LOW] + registers[REGISTER_ENVELOPE_HIGH] * 256,
    triangle,
    clock
  )
  local buzzer = envelope_mode
    and (SAWTOOTH_SHAPES[shape] ~= nil or triangle)
    and envelope_frequency >= BUZZER_MINIMUM_HZ
  local level
  if buzzer then
    level = LEVEL_MAXIMUM
  elseif envelope_mode then
    level = frame.envelope_level
  else
    level = band(amplitude, 0x0f)
  end
  local sound, frequency = nil, nil
  if level > 0 then
    if buzzer then
      sound = triangle and 'triangle' or SAWTOOTH_SHAPES[shape]
      frequency = envelope_frequency
    elseif noise_on then
      sound = 'noise'
      frequency = AyWaves.noise_rate(registers[REGISTER_NOISE], clock)
    elseif tone_on then
      sound = 'square'
      frequency = tone_frequency
    end
  end
  local midi = nil
  if sound and sound ~= 'noise' then
    midi = midi_of_frequency(frequency)
  end
  return {
    sound = sound,
    level = sound and level or 0,
    rate = sound and AyWaves.rate(sound, frequency) or nil,
    midi = midi,
    noise_octaves = sound == 'noise' and math.log(frequency) / math.log(2) or nil,
    tone_on = tone_on,
    noise_on = noise_on,
    buzzer = buzzer,
    loudness = sound and AyWaves.VOLUME_TABLE[level] or 0,
    bass = midi ~= nil and midi < BASS_MIDI,
  }
end

---The rounded pitch of a frame (nil when it has none).
---@param frame AyChannelFrame
---@return integer|nil
local function rounded_pitch(frame)
  return frame.midi and round(frame.midi) or nil
end

---The average pitch of `count` frames from `first` on when they all have a pitch within LEGATO_SPREAD, else nil.
---@param frames AyChannelFrame[]
---@param first integer
---@param count integer
---@return number|nil
local function held_pitch(frames, first, count)
  local low, high, sum = math.huge, -math.huge, 0
  for index = first, first + count - 1 do
    local frame = frames[index]
    if not frame or not frame.sound or not frame.midi then
      return nil
    end
    low, high, sum = math.min(low, frame.midi), math.max(high, frame.midi), sum + frame.midi
  end
  if high - low > LEGATO_SPREAD then
    return nil
  end
  return sum / count
end

---Notes of a channel (see the top of the file), each up to its last sounding frame (`sound_end`).
---@param frames AyChannelFrame[]
---@param raw AyFrame[]
---@param voice integer 1..3
---@param envelope_restarts_count boolean
---@return AyNote[]
local function notes_of_channel(frames, raw, voice, envelope_restarts_count)
  local starts = {}
  local function add_start(index)
    if starts[#starts] ~= index then
      starts[#starts + 1] = index
    end
  end
  local last_noise = nil
  for index, frame in ipairs(frames) do
    if frame.sound then
      local previous = frames[index - 1]
      -- Noise soon after the last noise frame belongs to the same drum (see the top of the file).
      local noise_turn = frame.sound == 'noise'
        and previous
        and previous.sound ~= 'noise'
        and not (last_noise and index - last_noise <= NOISE_ALTERNATION_FRAMES)
      local before = frames[index - 2]
      local legato = false
      if frame.midi and previous and previous.midi then
        local held_after = held_pitch(frames, index, STABLE_PITCH_FRAMES)
        local held_before = held_after and held_pitch(frames, index - STABLE_PITCH_FRAMES, STABLE_PITCH_FRAMES)
        legato = held_before ~= nil and math.abs(held_after - held_before) >= LEGATO_STEP
      end
      local envelope_mode = band(raw[index].registers[REGISTER_AMPLITUDE + voice - 1], AMPLITUDE_ENVELOPE) ~= 0
      if
        not previous
        or not previous.sound
        or noise_turn
        or (envelope_restarts_count and envelope_mode and raw[index].envelope_restarted)
        or legato
      then
        add_start(index)
      elseif frame.level - previous.level >= NOTE_LEVEL_JUMP then
        -- A rise: only its beginning starts a note, at the frame before when the level fell into it (see the top).
        local rising_before = before and before.sound and previous.level > before.level
        if not rising_before then
          local trough = before
            and before.sound
            and previous.level < before.level
            and (previous.sound ~= before.sound or rounded_pitch(previous) ~= rounded_pitch(before))
          add_start(trough and index - 1 or index)
        end
      end
      if frame.sound == 'noise' then
        last_noise = index
      end
    end
  end
  local notes = {}
  for position, start in ipairs(starts) do
    local next_start = starts[position + 1] or (#frames + 1)
    local sound_end = next_start
    while sound_end > start and not frames[sound_end - 1].sound do
      sound_end = sound_end - 1
    end
    if sound_end > start then
      notes[#notes + 1] = {
        voice = voice,
        start = start,
        -- The sounding frames and one silent frame after them (a note-off), at most up to the next note.
        length = math.min(sound_end + 1, next_start, #frames + 1) - start,
        sound_end = sound_end,
        instrument = '',
      }
    end
  end
  return notes
end

---Most frequent whole number of a list; the first of equally frequent ones.
---@param values integer[]
---@return integer|nil
local function most_frequent(values)
  local counts, order = {}, {}
  for _, value in ipairs(values) do
    if not counts[value] then
      order[#order + 1] = value
      counts[value] = 0
    end
    counts[value] = counts[value] + 1
  end
  local best = nil
  for _, value in ipairs(order) do
    if best == nil or counts[value] > counts[best] then
      best = value
    end
  end
  return best
end

---@param note AyNote
---@return integer
local function sounding_length(note)
  return note.sound_end - note.start
end

---The MIDI note a note mostly sounds on (a noise note: none, so A4).
---@param channels AyChannelFrame[][]
---@param note AyNote
---@return integer
local function main_midi_of(channels, note)
  local frames = channels[note.voice]
  local pitches = {}
  for index = note.start, note.sound_end - 1 do
    local midi = frames[index].midi
    if midi then
      pitches[#pitches + 1] = round(midi)
    end
  end
  return most_frequent(pitches) or MIDI_A4
end

---A pitch distance folded into -6 ..< 6 semitones (an octave apart counts as the same pitch).
---@param semitones number
---@return number
local function folded_octave(semitones)
  return (semitones + SEMITONES_PER_OCTAVE / 2) % SEMITONES_PER_OCTAVE - SEMITONES_PER_OCTAVE / 2
end

---Whether two notes play the same frames (see the top of the file).
---@param channels AyChannelFrame[][]
---@param first AyNote
---@param second AyNote
---@param main_midi table<AyNote, integer>
---@return boolean
local function plays_alike(channels, first, second, main_midi)
  local first_frames = channels[first.voice]
  local second_frames = channels[second.voice]
  local first_main = main_midi[first]
  local second_main = main_midi[second]
  local length = math.min(COMPARED_FRAMES, sounding_length(first), sounding_length(second))
  local first_pitches, second_pitches = {}, {}
  local first_count, second_count = 0, 0
  local pitched, mismatches = 0, 0
  local noise_frames, noise_difference = 0, 0
  -- The peaks of the compared frames: levels count below them.
  local first_peak, second_peak = 0, 0
  for offset = 0, length - 1 do
    first_peak = math.max(first_peak, first_frames[first.start + offset].level)
    second_peak = math.max(second_peak, second_frames[second.start + offset].level)
  end
  for offset = 0, length - 1 do
    local first_frame = first_frames[first.start + offset]
    local second_frame = second_frames[second.start + offset]
    if first_frame.sound ~= second_frame.sound then
      return false
    end
    if
      first_frame.sound
      and math.abs((first_frame.level - first_peak) - (second_frame.level - second_peak)) > LEVEL_TOLERANCE
    then
      return false
    end
    if first_frame.noise_octaves and second_frame.noise_octaves then
      noise_frames = noise_frames + 1
      noise_difference = noise_difference + first_frame.noise_octaves - second_frame.noise_octaves
    end
    if first_frame.midi then
      local pitch = folded_octave(round(first_frame.midi - first_main))
      if not first_pitches[pitch] then
        first_pitches[pitch] = true
        first_count = first_count + 1
      end
    end
    if second_frame.midi then
      local pitch = folded_octave(round(second_frame.midi - second_main))
      if not second_pitches[pitch] then
        second_pitches[pitch] = true
        second_count = second_count + 1
      end
    end
    if first_frame.midi and second_frame.midi then
      pitched = pitched + 1
      local difference = folded_octave(first_frame.midi - first_main - (second_frame.midi - second_main))
      if math.abs(difference) > PITCH_TOLERANCE then
        mismatches = mismatches + 1
      end
    end
  end
  if mismatches > pitched * PITCH_MISMATCH_SHARE then
    return false
  end
  if noise_frames > 0 and math.abs(noise_difference / noise_frames) > NOISE_OCTAVE_TOLERANCE then
    return false
  end
  if first_count ~= second_count then
    return false
  end
  for pitch in pairs(first_pitches) do
    if not second_pitches[pitch] then
      return false
    end
  end
  return true
end

---"square arp": what an instrument plays, as AY files have no instrument names. No level: its notes play at
---different levels (the pattern carries them).
---@param channels AyChannelFrame[][]
---@param representative AyNote
---@return string
local function instrument_name_of(channels, representative)
  local frames = channels[representative.voice]
  local sounds, seen = {}, {}
  local lowest, highest = math.huge, -math.huge
  for index = representative.start, representative.sound_end - 1 do
    local frame = frames[index]
    if frame.sound then
      local name = SOUND_NAMES[frame.sound]
      if not seen[name] then
        seen[name] = true
        sounds[#sounds + 1] = name
      end
      if frame.midi then
        lowest = math.min(lowest, frame.midi)
        highest = math.max(highest, frame.midi)
      end
    end
  end
  local arpeggio = highest - lowest >= 1 and ' arp' or ''
  return table.concat(sounds, ' ') .. arpeggio
end

---Analyzes a raw recording.
---@param raw AyRawRecording
---@param step fun(message: string|nil)|nil called now and then (keeps Renoise responsive)
---@return AyRecording
function AyAnalysis.analyze(raw, step)
  local channels = {}
  for voice = 1, CHANNEL_COUNT do
    local frames = {}
    for index, frame in ipairs(raw.frames) do
      frames[index] = AyAnalysis.channel_frame(frame, voice - 1, raw.ay_clock)
    end
    channels[voice] = frames
  end
  local restarts = 0
  for _, frame in ipairs(raw.frames) do
    if frame.envelope_restarted then
      restarts = restarts + 1
    end
  end
  local envelope_restarts_count = restarts < #raw.frames * ENVELOPE_REWRITE_SHARE

  local notes = {}
  for voice = 1, CHANNEL_COUNT do
    for _, note in ipairs(notes_of_channel(channels[voice], raw.frames, voice, envelope_restarts_count)) do
      notes[#notes + 1] = note
    end
  end
  table.sort(notes, function(a, b)
    if a.start ~= b.start then
      return a.start < b.start
    end
    return a.voice < b.voice
  end)

  -- Groups: longest notes first; the first note of a group is its representative.
  local main_midi = {}
  for _, note in ipairs(notes) do
    main_midi[note] = main_midi_of(channels, note)
  end
  local by_length = {}
  for index, note in ipairs(notes) do
    by_length[index] = note
  end
  table.sort(by_length, function(a, b)
    local a_length, b_length = sounding_length(a), sounding_length(b)
    if a_length ~= b_length then
      return a_length > b_length
    end
    if a.start ~= b.start then
      return a.start < b.start
    end
    return a.voice < b.voice
  end)
  local groups, group_of = {}, {}
  for index, note in ipairs(by_length) do
    local found = nil
    for _, group in ipairs(groups) do
      if plays_alike(channels, group.representative, note, main_midi) then
        found = group
        break
      end
    end
    if not found then
      found = { representative = note, first = note.start }
      groups[#groups + 1] = found
    end
    found.first = math.min(found.first, note.start)
    group_of[note] = found
    if step and index % 50 == 0 then
      step(('Finding instruments: %d of %d notes'):format(index, #notes))
    end
  end
  -- Instruments are numbered in the order they first play.
  table.sort(groups, function(a, b)
    return a.first < b.first
  end)
  local names = {}
  for index, group in ipairs(groups) do
    group.key = ('%03d'):format(index)
    names[group.key] = instrument_name_of(channels, group.representative)
  end
  local frame_count = 0
  for _, note in ipairs(notes) do
    note.instrument = group_of[note].key
    frame_count = math.max(frame_count, note.sound_end - 1)
  end
  if #notes == 0 then
    frame_count = #raw.frames
  end

  -- What the conversion does not take.
  local uses = {}
  local function use(name, count)
    uses[name] = (uses[name] or 0) + (count or 1)
  end
  for _, note in ipairs(notes) do
    local frames = channels[note.voice]
    local mixed, buzzer = false, false
    for index = note.start, note.sound_end - 1 do
      local frame = frames[index]
      mixed = mixed or (frame.sound == 'noise' and frame.tone_on)
      buzzer = buzzer or frame.buzzer
    end
    if mixed then
      use('tone mixed with noise (played as noise)')
    end
    if buzzer then
      use('buzzer (envelope as waveform, untested)')
    end
  end
  local volume_sample_frames = 0
  for voice = 1, CHANNEL_COUNT do
    for index, frame in ipairs(channels[voice]) do
      local amplitude = raw.frames[index].registers[REGISTER_AMPLITUDE + voice - 1]
      if not frame.sound and not frame.tone_on and not frame.noise_on and band(amplitude, 0x0f) > 0 then
        volume_sample_frames = volume_sample_frames + 1
      end
    end
  end
  if volume_sample_frames > 0 then
    use('volume samples (frames with tone and noise off)', volume_sample_frames)
  end
  if raw.beeper_frames > 0 then
    use('Spectrum beeper (not converted)', raw.beeper_frames)
  end
  if raw.overrun_frames > 0 then
    use('play routine longer than a frame', raw.overrun_frames)
  end

  return {
    frames = channels,
    notes = notes,
    frame_count = frame_count,
    frame_rate = raw.frame_rate,
    uses = uses,
    instrument_names = names,
    machine = raw.machine,
    ay_clock = raw.ay_clock,
  }
end

return AyAnalysis
