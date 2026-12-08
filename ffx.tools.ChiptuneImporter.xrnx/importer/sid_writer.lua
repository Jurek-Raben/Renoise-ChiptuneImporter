-- Turns a SID recording into Renoise instruments and pattern data. The AY import (`AyImport`) uses it too, with a
-- `NoteSource` of its own for the frames, samples and names of its chip.
--
-- Every note becomes a phrase from its recorded frames (phase 1): the waveform and pulse width of every frame select a
-- sample (one cycle of the waveform, phase kept across waveform changes like the oscillator), the frequency is the
-- exact pitch. The volume is split: the phrase holds the course of the note's envelope level, normalized to its peak,
-- and the pattern holds the level of the note (its peak · master volume) in the volume column, which Renoise multiplies
-- with the phrase's volume (measured in Renoise 3.5.4: a pattern volume also scales phrase lines with a volume of
-- their own, and a volume without note changes the playing phrase and lasts across its sample switches). Changes of
-- the master volume during a note become such volumes without note. So notes that sound alike at different levels share
-- a phrase. Notes that play one sample throughout and the same frames at another pitch share a phrase with key
-- tracking "transpose" (the pattern note sets the pitch; measured exact in Renoise 3.5.4); all phrases use
-- "transpose" relative to their trigger note, so they also play live from the keyboard. Notes of an instrument with
-- the same frames share a phrase, and a note whose frames start another note's frames (volumes scaled alike) plays
-- that note's phrase (the next note cuts it anyway). The patterns follow the song's
-- row grid (`SidGrid`), at twice its resolution when that places more notes on lines or loses less: every note
-- start is a note with its phrase (0Zxx) on the line of its frame, the rest of the frame in the delay column. A note
-- that falls silent before the next note of its voice ends there: its phrase stops one silent frame later with a
-- note-off, and the pattern gets a note-off at the same time (so notes that differ only in the silence after them
-- share a phrase, and the pattern shows the note's length). For a source with `vibrato` (AY, optional), a vibrato of a
-- note that plays one sample from the vibrato on (`SidVibrato`) goes into the pattern as 0Vxy on every line (measured
-- in Renoise 3.5.4: x · 0.0807 cycles per line, y/8 semitone, a sine); the phrase holds the vibrato's center from its
-- first crossing on, so such notes can share a phrase transposed.
-- For a source with `slides` (AY, always), a pitch slide at the end of a note (`take_slide`) goes into the pattern
-- as 0Uxx / 0Dxx (measured in Renoise 3.5.4: xx/16 semitone per line); the phrase holds the slide's first pitch.

local bit = require('bit')

local Tables = require('ahx.tables')
local Timing = require('ahx.timing')
local SidCpu = require('sid.cpu')
local SidWaves = require('sid.waves')
local PaulaWriter = require('importer.paula_writer')
local SidGrid = require('sid.grid')
local SidVibrato = require('sid.vibrato')
local PhraseSet = require('importer.phrase_set')
local ProcessSlicer = require('importer.process_slicer')
local Util = require('importer.util')

local SidWriter = {}

-- Phrases have at most 512 lines, and the phrase adds one after the frames (the held last frame or a note-off).
local MAX_NOTE_FRAMES = 511
SidWriter.MAX_NOTE_FRAMES = MAX_NOTE_FRAMES
-- Most distinct waveforms (with pulse widths) of one instrument; fine tune and note start copies come on top.
local MAX_WAVES = 96
local MAX_PHRASES = PhraseSet.MAX_PHRASES
-- Renoise holds at most 255 instruments.
local MAX_INSTRUMENTS = 255
-- Bars per pattern (fewer when they exceed MAX_PATTERN_LINES).
SidWriter.PATTERN_BARS = 4
local MAX_PATTERN_LINES = 512
-- Pattern lines per line of the row grid when that places more notes exactly on a line (notes between the grid's
-- lines) or the grid's own lines lose notes (two starts on one line of a voice) or volume changes (several on one
-- line).
SidWriter.FINE_LINE_FACTOR = 2
-- Phrase volume of a note's peak (the phrase writer doubles it to 0x80).
local VOLUME_STEPS = 64
-- Steps of the normalized phrase volume a note may differ by from a longer note's phrase it plays (rounding).
local VOLUME_TOLERANCE = 1
-- Highest pattern volume.
local PATTERN_VOLUME_MAXIMUM = 0x80
-- Renoise's pattern vibrato 0Vxy (measured in Renoise 3.5.4): x · VIBRATO_CYCLES_PER_LINE cycles per pattern line
-- (independent of the ticks per line), depth y/8 semitone, a sine; it needs 0V on every line.
local VIBRATO_CYCLES_PER_LINE = 0.0807
local VIBRATO_DEPTH_STEPS = 8
-- Renoise's pattern slides 0Uxx / 0Dxx (measured in Renoise 3.5.4): xx/16 semitone per line (independent of the ticks
-- per line, spread over them), the shift lasts across the phrase's note lines, glides and sample switches and ends
-- with the next pattern note.
local SLIDE_STEPS = 16
local MAX_SLIDE_AMOUNT = 0xff
-- A slide: the pitch moves in one direction by at least MIN_SLIDE semitones, in at least MIN_SLIDE_FRAMES frames, by at
-- most MAX_SLIDE_STEP semitones per frame (larger jumps are arpeggios); frames may hold or turn back by
-- SLIDE_TOLERANCE.
local MIN_SLIDE = 0.5
local MIN_SLIDE_FRAMES = 3
local MAX_SLIDE_STEP = 2
local SLIDE_TOLERANCE = 1 / 32

---Renoise pitch of an oscillator frequency: a cycle has SidWaves.CYCLE_LENGTH frames of the sample.
---@param frequency integer
---@param tuning integer
---@return number|nil nil for frequency 0
local function pitch_of(frequency, tuning)
  if frequency <= 0 then
    return nil
  end
  local hz = frequency * SidCpu.CLOCK / 16777216
  local sample_rate = Tables.TUNINGS[tuning].sample_rate
  return 48 + 12 * math.log(hz * SidWaves.CYCLE_LENGTH / sample_rate) / math.log(2)
end

---The phrase frames of a note.
---@param recording SidRecording
---@param note SidNote
---@param tuning integer
---@return table[] frames { state, pitch, level, restart }
local function note_frames(recording, note, tuning)
  local frames = {}
  local voice_frames = recording.frames[note.voice]
  local last_pitch = nil
  for offset = 0, math.min(note.length, MAX_NOTE_FRAMES) - 1 do
    local frame = voice_frames[note.start + offset]
    local key = SidWaves.key(frame.control, frame.pulse_width)
    local pitch = pitch_of(frame.frequency, tuning)
    if not pitch then
      key = nil
    end
    pitch = pitch or last_pitch or 48
    last_pitch = pitch
    -- The envelope only: the master volume goes into the pattern (`SID_SOURCE.master`).
    frames[#frames + 1] = {
      state = key,
      pitch = math.max(0, math.min(119, pitch)),
      level = key and frame.level / 255 or 0,
      restart = offset == 0,
    }
  end
  return frames
end

---Sets the phrase volume (0..VOLUME_STEPS) of a note's frames: their level normalized to the note's peak.
---@param frames table[] with `level` (0..1)
---@return number peak level of the note (0 when silent)
local function normalize(frames)
  local peak = 0
  for _, frame in ipairs(frames) do
    peak = math.max(peak, frame.level)
  end
  for _, frame in ipairs(frames) do
    frame.volume = peak > 0 and math.floor(frame.level / peak * VOLUME_STEPS + 0.5) or 0
  end
  return peak
end

---Cuts the silence at the end of a note's frames down to one silent frame (the phrase ends there with a note-off) and
---returns where the note falls silent for good, for a note-off in the pattern. Silence inside the note stays; a silent
---note and a note longer than its frames (MAX_NOTE_FRAMES, the rest is not known to be silent) are kept as they are.
---@param frames table[] normalized (`volume`)
---@param length integer frames of the note
---@return integer|nil offset 0-based frame of the note where it falls silent, nil when it sounds to its end
local function trim_silence(frames, length)
  local last = 0
  for index, frame in ipairs(frames) do
    if frame.volume > 0 then
      last = index
    end
  end
  if last == 0 or last >= #frames or #frames < length then
    return nil
  end
  for index = #frames, last + 2, -1 do
    frames[index] = nil
  end
  return last
end

---The Renoise note a note's phrase is triggered with: its first sounding pitch, rounded.
---@param frames table[]
---@return integer
local function trigger_note_of(frames)
  local first_pitch = frames[1].pitch
  for _, frame in ipairs(frames) do
    if frame.state then
      first_pitch = frame.pitch
      break
    end
  end
  return math.max(0, math.min(119, math.floor(first_pitch + 0.5)))
end

---A key of a note's frames relative to its trigger note, for notes that can share a phrase across pitches (key
---tracking "transpose"): all frames with a sound play the same sample state, and all pitches have the same fraction of
---a semitone at the finest fine tune (pitch jumps by whole semitones are glides in the phrase, which keep the sample).
---Notes that switch samples (waveform, pulse width, fine tune: vibrato, slides) cannot share: the phase-continuous
---sample offsets (0Sxx) of their phrase depend on the absolute pitch.
---@param frames table[] normalized (`volume`)
---@param trigger_note integer
---@return string|nil key nil when the note switches samples
---@return integer lowest rounded pitch of the frames
---@return integer highest rounded pitch of the frames
local function relative_key(frames, trigger_note)
  local steps = PhraseSet.FINE_STEPS_PER_SEMITONE
  local state, fraction = nil, nil
  local low, high = 119, 0
  local parts = {}
  for index, frame in ipairs(frames) do
    local steps_pitch = math.floor(frame.pitch * steps + 0.5)
    if frame.state then
      if (state and frame.state ~= state) or (fraction and steps_pitch % steps ~= fraction) then
        return nil, 0, 0
      end
      state, fraction = frame.state, steps_pitch % steps
    end
    local rounded = math.floor(frame.pitch + 0.5)
    low, high = math.min(low, rounded), math.max(high, rounded)
    parts[index] = ('%s/%d/%d'):format(frame.state or '-', steps_pitch - trigger_note * steps, frame.volume)
  end
  if not state then
    return nil, 0, 0
  end
  return table.concat(parts, ';'), low, high
end

---Finds a vibrato in a note that plays one sample state from the vibrato on (`SidVibrato`) and gives its frames the
---vibrato's center from its first crossing on (octave flicks kept): the pattern plays the vibrato (0Vxy). Notes that
---switch samples during the vibrato (pulse width modulation) keep their pitches: the phase-continuous sample offsets
---(0Sxx) of their phrase follow the phrase's pitch, which the pattern vibrato would leave.
---@param frames table[]
---@return table|nil vibrato { start, last (0-based frames of the note; last nil when it sounds to the end of its
---frames), rate (cycles per frame), depth (semitones) }
local function take_vibrato(frames)
  local first, last = nil, nil
  for index, frame in ipairs(frames) do
    if frame.state then
      first = first or index
      last = index
    end
  end
  if not first then
    return nil
  end
  local pitches = {}
  for index = first, last do
    pitches[#pitches + 1] = frames[index].pitch
  end
  local vibrato = SidVibrato.find(pitches)
  if not vibrato then
    return nil
  end
  -- One sample state from the vibrato on (an attack in another waveform before it is fine: Last Ninja 3).
  local start = first + vibrato.start - 1
  local state = nil
  for index = start, last do
    local frame_state = frames[index].state
    if frame_state then
      if state and frame_state ~= state then
        return nil
      end
      state = frame_state
    end
  end
  for index = start, #frames do
    local octave = vibrato.octaves[math.min(index, last) - first + 1]
    frames[index].pitch = math.max(0, math.min(119, vibrato.pitch + 12 * octave))
  end
  return {
    start = start - 1,
    last = last < #frames and last - 1 or nil,
    rate = vibrato.rate,
    depth = vibrato.depth,
  }
end

---Finds a pitch slide at the end of a note: from where the note plays its last sample state on to its last sounding
---frame, the pitch moves in one direction (see MIN_SLIDE and the other limits; holds are fine, e.g. a slide after a
---held start). Gives those frames the slide's first pitch: the pattern plays the slide (0Uxx / 0Dxx, cleaner than the
---phrase's glides, which step by whole semitones at the fine tune of the slide's first frame). An attack in another
---sound before it is fine (the toms of Saboteur 2, channel B: one frame of noise, then a falling square).
---@param frames table[]
---@return table|nil slide { start, last (0-based frames of the note), shifts (semitones against the first pitch per
---0-based frame from start to last) }
local function take_slide(frames)
  local last = nil
  for index = #frames, 1, -1 do
    if frames[index].state then
      last = index
      break
    end
  end
  if not last then
    return nil
  end
  local state = frames[last].state
  local first = last
  while first > 1 and frames[first - 1].state == state do
    first = first - 1
  end
  local base = frames[first].pitch
  local total = frames[last].pitch - base
  if math.abs(total) < MIN_SLIDE then
    return nil
  end
  local direction = total > 0 and 1 or -1
  local moving = 0
  for index = first + 1, last do
    local step = (frames[index].pitch - frames[index - 1].pitch) * direction
    if step < -SLIDE_TOLERANCE or step > MAX_SLIDE_STEP then
      return nil
    end
    if step > SLIDE_TOLERANCE then
      moving = moving + 1
    end
  end
  if moving < MIN_SLIDE_FRAMES then
    return nil
  end
  local shifts = {}
  for index = first, last do
    shifts[index - 1] = frames[index].pitch - base
  end
  for index = first, #frames do
    frames[index].pitch = base
  end
  return { start = first - 1, last = last - 1, shifts = shifts }
end

---A key of a note's frames (pitch to 1/100 semitone).
---@param frames table[]
---@return string
local function frames_key(frames)
  local parts = {}
  for index, frame in ipairs(frames) do
    parts[index] = ('%s/%d/%d'):format(frame.state or '-', math.floor(frame.pitch * 100 + 0.5), frame.volume)
  end
  return table.concat(parts, ';')
end

---When a note's frames begin like a longer note's (same states and pitches, volumes scaled alike), the pattern level
---(0..1) at which the longer note's phrase plays the shorter note: a note cut during its attack peaks lower than the
---longer note, so its normalized volumes are compared at the scale of the longer note's volume at the shorter note's
---peak.
---@param longer { frames: table[], peak: number }
---@param shorter { frames: table[], peak: number }
---@return number|nil level nil when the frames differ
local function prefix_level(longer, shorter)
  if #shorter.frames > #longer.frames then
    return nil
  end
  local reference = nil
  if shorter.peak > 0 then
    for index, frame in ipairs(shorter.frames) do
      if frame.volume == VOLUME_STEPS then
        reference = longer.frames[index].volume
        break
      end
    end
    if not reference or reference == 0 then
      return nil
    end
  end
  for index, frame in ipairs(shorter.frames) do
    local other = longer.frames[index]
    if other.state ~= frame.state or math.abs(other.pitch - frame.pitch) > 0.005 then
      return nil
    end
    -- A silent note plays the phrase at level 0.
    if reference and math.abs(other.volume * VOLUME_STEPS / reference - frame.volume) > VOLUME_TOLERANCE then
      return nil
    end
  end
  if not reference then
    return 0
  end
  local level = shorter.peak * VOLUME_STEPS / reference
  if level > 1 then
    return nil
  end
  return level
end

---@class NoteSource
---@field note_frames fun(recording: table, note: table, tuning: integer): table[] the phrase frames of a note
---{ state (key or nil when silent), pitch, level (0..1, amplitude), restart }, at most MAX_NOTE_FRAMES
---@field master (fun(recording: table, voice: integer, frame: integer): number)|nil volume (0..1) of the whole chip in
---a frame, applied in the pattern; nil = always full
---@field make_state fun(frame: table, index: integer): PaulaState the sample state of a frame's key
---@field describe fun(state: PaulaState): string sample name
---@field instrument_name fun(recording: table, number: integer, key: string): string
---@field label string in the log
---@field vibrato boolean|nil vibratos of notes with one sample state become pattern vibrato (0Vxy)
---@field slides boolean|nil pitch slides of notes with one sample state become pattern slides (0Uxx / 0Dxx)

---The C64 SID.
---@type NoteSource
local SID_SOURCE = {
  note_frames = note_frames,
  master = function(recording, voice, frame)
    local state = recording.frames[voice][frame]
    return state and state.volume / 15 or nil
  end,
  make_state = function(frame, index)
    if frame.state == 'noise' then
      return PaulaWriter.noise_state('noise', SidWaves.noise())
    end
    local state = PaulaWriter.wave_state(index, SidWaves.cycle(frame.state))
    state.key = frame.state
    return state
  end,
  describe = function(state)
    if state.id == 'noise' then
      return 'Noise'
    end
    local waves = tonumber(state.key:sub(1, 2), 16)
    local names = {}
    if bit.band(waves, 0x10) ~= 0 then
      names[#names + 1] = 'Tri'
    end
    if bit.band(waves, 0x20) ~= 0 then
      names[#names + 1] = 'Saw'
    end
    if bit.band(waves, 0x40) ~= 0 then
      names[#names + 1] = ('Pulse %d'):format(tonumber(state.key:sub(4)))
    end
    return table.concat(names, '+')
  end,
  instrument_name = function(_, number, key)
    return ('SID %02d %s'):format(number, key:sub(1, 4))
  end,
  label = 'SID',
  -- No vibrato detection for SID (by decision): vibratos stay in the phrase.
}

---Fills a Renoise instrument with the samples and phrases of note recordings (one phrase each).
---@param target renoise.Instrument
---@param name string
---@param number integer 1-based instrument number
---@param entries table[] { frames, uses, ... } at most MAX_PHRASES; gets simulation, state_view, trigger_note
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@param instrument_options AhxImportOptions
---@param source NoteSource
---@return table<string, integer> phrase index by entry index (as string)
local function build_instrument(target, name, number, entries, plan, report, options, instrument_options, source)
  -- The states of all recordings together, then one view per recording.
  local all_frames, offsets = {}, {}
  for index, entry in ipairs(entries) do
    offsets[index] = #all_frames
    for _, frame in ipairs(entry.frames) do
      all_frames[#all_frames + 1] = frame
    end
  end
  local state_set, thinned = PaulaWriter.collect_states(all_frames, MAX_WAVES, source.make_state)
  if thinned then
    report('waveforms thinned out (more than 96 different waveforms in one instrument)')
  end

  local variants = {}
  for index, entry in ipairs(entries) do
    local frame_states = {}
    for frame_index = 1, #entry.frames do
      frame_states[frame_index] = state_set.frame_states[offsets[index] + frame_index]
    end
    -- The last frame holds: a two-line loop when audible, a note-off when silent (see `PhraseBuilder`).
    entry.simulation = { frames = entry.frames, loop_start = #entry.frames, loop_end = #entry.frames }
    entry.state_view = { states = state_set.states, frame_states = frame_states }
    entry.trigger_note = trigger_note_of(entry.frames)
    variants[index] = { key = tostring(index), note = entry.trigger_note, uses = entry.uses, entry = entry }
  end

  return PaulaWriter.fill(target, {
    name = name,
    number = number,
    state_set = state_set,
    usage = { notes = {}, variants = variants, square_offsets = {}, center_note = 48 },
    variant_count = #variants,
    program_mode = true,
    plan = plan,
    frames_per_second = Timing.frames_per_second(plan),
    report = report,
    options = instrument_options,
    build_plain = function()
      error(('%s instruments have no plain phrases'):format(source.label))
    end,
    build_variant = function(variant, fine_steps)
      local entry = variant.entry
      local data = PaulaWriter.phrase(
        entry.simulation,
        entry.state_view,
        entry.trigger_note,
        Timing.frames_per_second(plan),
        fine_steps,
        options.tuning,
        nil,
        function(frame)
          return frame.pitch
        end
      )
      -- Every phrase transposes relative to its trigger note: the pattern plays it at that note (no transposition),
      -- notes at other pitches that share it play it transposed (`PhraseWriter`, band limit in `PhraseSet`), and the
      -- instrument can be played live from the keyboard (Program mode; phrases that switch samples get slightly wrong
      -- 0Sxx phases there, band-limited samples are made for the song's pitches).
      data.transpose = { base_note = entry.trigger_note, up = entry.transpose_up or 0 }
      return data
    end,
    describe = source.describe,
  })
end

---Writes the instruments of a recording into the current song.
---@param recording SidRecording
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@param source NoteSource|nil the chip (the C64 SID when nil)
---@return table<SidNote, table> what every note plays { instrument, phrase, note, level, silent_at, vibrato, slide }:
---the level (0..1, without the master volume) of the phrase's volume and the 0-based frame of the note where it falls
---silent for good (nil when it sounds to its end)
function SidWriter.write_instruments(recording, plan, report, options, source)
  source = source or SID_SOURCE
  local rns = renoise.song()
  -- Notes by instrument, in order of the instruments' first notes.
  local groups, order = {}, {}
  for _, note in ipairs(recording.notes) do
    if not groups[note.instrument] then
      groups[note.instrument] = {}
      order[#order + 1] = note.instrument
    end
    table.insert(groups[note.instrument], note)
  end

  -- No keys to fill: the phrases are notes of the song, not playable pitches.
  local instrument_options = {}
  for key, value in pairs(options) do
    instrument_options[key] = value
  end
  instrument_options.fill_notes = false

  local played = {}
  local number = 0
  local note_count, phrase_count, transposed_count, vibrato_count, slide_count = 0, 0, 0, 0, 0
  for _, instrument_key in ipairs(order) do
    ProcessSlicer.step(('Instrument %d of %d'):format(number + 1, #order))
    -- Distinct note recordings (volumes normalized, silence at the end cut), longest first; notes with the same frames
    -- at another pitch share a phrase transposed (`relative_key`), shorter ones that start a longer one share it.
    -- Every note keeps its level and where it falls silent for the pattern.
    local recordings = {}
    for _, note in ipairs(groups[instrument_key]) do
      local frames = source.note_frames(recording, note, options.tuning)
      local vibrato = source.vibrato and take_vibrato(frames) or nil
      if vibrato then
        vibrato_count = vibrato_count + 1
      end
      local slide = not vibrato and source.slides and take_slide(frames) or nil
      if slide then
        slide_count = slide_count + 1
      end
      local peak = normalize(frames)
      local silent_at = trim_silence(frames, note.length)
      local trigger_note = trigger_note_of(frames)
      local relative, low, high = relative_key(frames, trigger_note)
      recordings[#recordings + 1] = {
        note = note,
        frames = frames,
        peak = peak,
        silent_at = silent_at,
        vibrato = vibrato,
        slide = slide,
        trigger_note = trigger_note,
        relative = relative,
        low = low,
        high = high,
      }
    end
    note_count = note_count + #recordings
    table.sort(recordings, function(a, b)
      return #a.frames > #b.frames
    end)
    local kept, by_key, by_relative = {}, {}, {}
    for _, entry in ipairs(recordings) do
      local key = frames_key(entry.frames)
      local shared = by_key[key]
      entry.level = entry.peak
      if not shared and entry.relative then
        local candidate = by_relative[entry.relative]
        local shift = candidate and entry.trigger_note - candidate.trigger_note
        if candidate and candidate.low + shift >= 0 and candidate.high + shift <= 119 then
          shared = candidate
          entry.transposed = true
          candidate.transpose_up = math.max(candidate.transpose_up or 0, shift)
        end
      end
      if not shared then
        for _, candidate in ipairs(kept) do
          local level = prefix_level(candidate, entry)
          if level then
            shared = candidate
            entry.level = level
            break
          end
        end
      end
      if shared then
        shared.uses = shared.uses + 1
        shared.first = math.min(shared.first, entry.note.start)
        entry.shared = shared
      else
        entry.uses = 1
        entry.first = entry.note.start
        kept[#kept + 1] = entry
        by_key[key] = entry
        if entry.relative and not by_relative[entry.relative] then
          by_relative[entry.relative] = entry
        end
      end
    end
    -- An instrument with more distinct notes than phrases is split into several Renoise instruments (parts) of up to
    -- MAX_PHRASES phrases each, in the order the notes first play, so every note keeps its own pitch (a note that
    -- played another note's phrase sounded at that note's pitch: rob hubbard - commando, the bass from pattern 3).
    table.sort(kept, function(a, b)
      return a.first < b.first
    end)
    local parts = {}
    for index, entry in ipairs(kept) do
      local part = math.floor((index - 1) / MAX_PHRASES) + 1
      parts[part] = parts[part] or {}
      table.insert(parts[part], entry)
    end
    if #parts > 1 then
      Util.log('%s instrument %s: %d notes split into %d instruments', source.label, instrument_key, #kept, #parts)
    end

    for part_index, part in ipairs(parts) do
      local audible = false
      for _, entry in ipairs(part) do
        for _, frame in ipairs(entry.frames) do
          audible = audible or frame.volume > 0
        end
      end

      if not audible then
        -- Silent notes are left out of the patterns.
        for _, entry in ipairs(part) do
          entry.silent = true
        end
        Util.log('%s instrument %s: silent, left out', source.label, instrument_key)
      elseif number >= MAX_INSTRUMENTS then
        -- No instrument left: the notes of this part play a phrase of an earlier part (see below).
        report('notes beyond the instrument limit (play a phrase of the same instrument)')
      else
        number = number + 1
        if number > #rns.instruments then
          rns:insert_instrument_at(number)
        end
        local target = rns.instruments[number]
        local name = source.instrument_name(recording, number, instrument_key)
        if #parts > 1 then
          name = ('%s (%d/%d)'):format(name, part_index, #parts)
        end
        target:clear()
        target.name = name
        target.volume = math.db2lin(PhraseSet.INSTRUMENT_VOLUME_DB)
        local variant_index =
          build_instrument(target, name, number, part, plan, report, options, instrument_options, source)
        phrase_count = phrase_count + #part
        for index, entry in ipairs(part) do
          entry.target = { instrument = number, phrase = variant_index[tostring(index)], note = entry.trigger_note }
          if entry.transpose_up then
            transposed_count = transposed_count + 1
          end
        end
      end
    end

    -- What every note plays: its own phrase, else (instrument limit) a phrase of the same pitch, else the first one.
    local by_note, first_target = {}, nil
    for _, entry in ipairs(kept) do
      if entry.target then
        first_target = first_target or entry.target
        by_note[entry.trigger_note] = by_note[entry.trigger_note] or entry.target
      end
    end
    for _, entry in ipairs(recordings) do
      local own = entry.shared or entry
      local target = own.target or (own.trigger_note and by_note[own.trigger_note]) or first_target
      if target and not own.silent then
        -- A note sharing a phrase transposed plays it at its own pitch.
        local transposed = entry.transposed and target == own.target
        played[entry.note] = {
          instrument = target.instrument,
          phrase = target.phrase,
          note = transposed and entry.trigger_note or target.note,
          level = entry.level,
          silent_at = entry.silent_at,
          vibrato = entry.vibrato,
          slide = entry.slide,
        }
      end
    end
  end
  Util.log(
    '%s: %d notes play %d phrases (%d of them transposed), %d notes with pattern vibrato, %d with pattern slide',
    source.label,
    note_count,
    phrase_count,
    transposed_count,
    vibrato_count,
    slide_count
  )
  return played
end

---Pattern volume (0..0x80) of a level (0..1); an audible level stays at least 1.
---@param level number
---@return integer
local function pattern_volume(level)
  if level <= 0 then
    return 0
  end
  return math.max(1, math.min(PATTERN_VOLUME_MAXIMUM, math.floor(level * PATTERN_VOLUME_MAXIMUM + 0.5)))
end

---Pattern data of the recording on the row grid at `factor` lines per grid line (see `SidWriter.patterns`).
---@param recording SidRecording
---@param played table<SidNote, table>
---@param grid SidRowGrid
---@param source NoteSource
---@param factor integer
---@return table sequence
---@return table converter
---@return integer lines_per_row
---@return { dropped: integer, merged: integer, on_line: integer, clamped: integer } stats notes left out (closer than a
---pattern line), volume changes overwritten by a later one on the same line, notes exactly on a line (no delay),
---vibratos whose speed or depth exceeds F, slide lines beyond FF
local function build_patterns(recording, played, grid, source, factor)
  local lines_per_row, lines_per_step = SidGrid.lines(grid)
  lines_per_row = lines_per_row * factor
  lines_per_step = lines_per_step * factor
  local lines_per_frame = lines_per_step / SidGrid.step_frames(grid)
  local bar_lines = SidGrid.bar_rows(grid) * lines_per_row
  local bars = math.max(1, math.min(SidWriter.PATTERN_BARS, math.floor(MAX_PATTERN_LINES / bar_lines)))
  local lines = math.min(MAX_PATTERN_LINES, bars * bar_lines)
  -- Line of a frame on the grid (0-based, from the grid offset) and the rest as delay (0..255).
  local function line_of(frame)
    local position = SidGrid.step_position(grid, frame) * lines_per_step
    local line = math.floor(position)
    return line, math.floor((position - line) * 256)
  end
  local sequence = { segments = {}, loop_to = nil, truncated = false }
  -- Up to the line of the last frame (0-based frame_count - 1; frame_count itself is one past the end and landed on
  -- the first line of an extra pattern when the song ends exactly on a pattern, Amaurote).
  local count = math.max(1, math.ceil((line_of(recording.frame_count - 1) + 1) / lines))
  if count > 1000 then
    count = 1000
    sequence.truncated = true
  end
  for index = 1, count do
    sequence.segments[index] = { position = index - 1, first_row = 0, last_row = lines - 1, cells = { {}, {}, {}, {} } }
  end

  ---The cells of a voice and the line (1-based) in the segment of a line index; nil beyond the segments.
  local function cells_at(voice, line_index)
    local segment = sequence.segments[math.floor(line_index / lines) + 1]
    if not segment then
      return nil, nil
    end
    return segment.cells[voice], line_index % lines + 1
  end

  ---Master volume of the chip in a frame (1-based), the last known one beyond the recording.
  local function master_at(voice, frame, last)
    if not source.master then
      return 1
    end
    return source.master(recording, voice, frame) or last or 1
  end

  ---0Vxy of a vibrato at these lines, nil when its depth rounds to 0; counts clamped speeds and depths.
  local clamped = 0
  local function vibrato_effect(vibrato)
    local x = math.floor(vibrato.rate / (VIBRATO_CYCLES_PER_LINE * lines_per_frame) + 0.5)
    local y = math.floor(vibrato.depth * VIBRATO_DEPTH_STEPS + 0.5)
    if y < 1 then
      return nil
    end
    if x > 15 or y > 15 then
      clamped = clamped + 1
    end
    x, y = math.max(1, math.min(15, x)), math.min(15, y)
    return { number = '0V', amount = x * 16 + y }
  end

  -- uses_vibrato: the second effect column is used (pattern vibrato or slides).
  local uses_delay, uses_vibrato, slide_clamped = false, false, 0
  local dropped, merged, on_line = 0, 0, 0
  for _, note in ipairs(recording.notes) do
    local target = played[note]
    -- The recorder counts frames from 1, the grid from 0. Frames before the grid start go to its first line.
    local line_index, delay = line_of(note.start - 1)
    if line_index < 0 then
      line_index, delay = 0, 0
    end
    local cells, line = cells_at(note.voice, line_index)
    if target and target.phrase and cells then
      if cells[line] and cells[line].note then
        dropped = dropped + 1
      else
        local master = master_at(note.voice, note.start)
        local cell = {
          note = target.note,
          instrument = target.instrument - 1,
          volume = pattern_volume(target.level * master),
          delay = delay > 0 and delay or nil,
          effects = { { number = '0Z', amount = target.phrase } },
        }
        cells[line] = cell
        uses_delay = uses_delay or delay > 0
        if delay == 0 then
          on_line = on_line + 1
        end
        -- Changes of the master volume while the note sounds: a volume without note on the line of the change (no
        -- delay; the last change within a line wins). Lines of other notes keep their own volume.
        local sounding = target.silent_at or note.length
        local last = cell.volume
        for frame = note.start + 1, note.start + sounding - 1 do
          master = master_at(note.voice, frame, master)
          local volume = pattern_volume(target.level * master)
          if volume ~= last then
            last = volume
            local change_cells, change_line = cells_at(note.voice, (line_of(frame - 1)))
            if change_cells then
              local existing = change_cells[change_line]
              if existing == nil then
                change_cells[change_line] = { volume = volume, effects = {} }
              elseif existing == cell or not (existing.note or existing.note_off) then
                -- A line with only a vibrato loses no volume change.
                if existing.volume then
                  merged = merged + 1
                end
                existing.volume = volume
              end
            end
          end
        end
        -- Where the note falls silent for good: a note-off, at the same time as the phrase's own note-off (shows the
        -- note's length; the phrase ends the note anyway). Not on the line of the note itself; a later note on the
        -- line replaces it.
        if target.silent_at then
          local off_index, off_delay = line_of(note.start - 1 + target.silent_at)
          local off_cells, off_line = cells_at(note.voice, off_index)
          if off_index >= 0 and off_cells and off_cells[off_line] ~= cell then
            local existing = off_cells[off_line]
            if existing == nil or not (existing.note or existing.note_off) then
              off_cells[off_line] = { note_off = true, delay = off_delay > 0 and off_delay or nil, effects = {} }
              uses_delay = uses_delay or off_delay > 0
            end
          end
        end
        -- A vibrato: 0Vxy in the second effect column on every line from the line whose middle lies behind its start
        -- to the line of its last sounding frame, on the note's own line, empty lines and volume changes (not on lines
        -- of other notes or note-offs).
        local vibrato = target.vibrato and vibrato_effect(target.vibrato)
        if vibrato then
          local first_index, first_delay = line_of(note.start - 1 + target.vibrato.start)
          if first_delay > 128 then
            first_index = first_index + 1
          end
          local last_frame = target.vibrato.last or (note.length - 1)
          if target.silent_at then
            last_frame = math.min(last_frame, target.silent_at - 1)
          end
          local last_index = line_of(note.start - 1 + last_frame)
          for vibrato_index = math.max(0, first_index), last_index do
            local vibrato_cells, vibrato_line = cells_at(note.voice, vibrato_index)
            if vibrato_cells then
              local existing = vibrato_cells[vibrato_line]
              if existing == nil then
                existing = { effects = {} }
                vibrato_cells[vibrato_line] = existing
              end
              if existing == cell or not (existing.note or existing.note_off) then
                existing.effects[2] = vibrato
                uses_vibrato = true
              end
            end
          end
        end
        -- A slide: 0Uxx / 0Dxx in the second effect column. Every line slides to the shift of the last frame that
        -- starts in it (Renoise spreads the slide over the line's ticks, the first one included), the rounding carried
        -- on. Not on the line of a delayed note (only the part after the note would arrive, measured; its share goes
        -- to the next line); it ends at the line of the last sounding frame or at the next note or note-off of the
        -- voice (a pattern note ends the shift anyway).
        if target.slide then
          local slide = target.slide
          local last_frame = slide.last
          if target.silent_at then
            last_frame = math.min(last_frame, target.silent_at - 1)
          end
          local shifts, first_index, last_index = {}, nil, nil
          for frame = slide.start, last_frame do
            local slide_index = line_of(note.start - 1 + frame)
            shifts[slide_index] = slide.shifts[frame]
            first_index = first_index or slide_index
            last_index = slide_index
          end
          local written, shift = 0, 0
          for slide_index = math.max(0, first_index or 0), last_index or -1 do
            shift = shifts[slide_index] or shift
            local slide_cells, slide_line = cells_at(note.voice, slide_index)
            if not slide_cells then
              break
            end
            local existing = slide_cells[slide_line]
            if existing and existing ~= cell and (existing.note or existing.note_off) then
              break
            end
            if not (existing == cell and cell.delay) then
              local amount = math.floor(shift * SLIDE_STEPS + 0.5) - written
              if math.abs(amount) > MAX_SLIDE_AMOUNT then
                slide_clamped = slide_clamped + 1
                amount = amount > 0 and MAX_SLIDE_AMOUNT or -MAX_SLIDE_AMOUNT
              end
              if amount ~= 0 then
                if existing == nil then
                  existing = { effects = {} }
                  slide_cells[slide_line] = existing
                end
                existing.effects[2] = { number = amount > 0 and '0U' or '0D', amount = math.abs(amount) }
                written = written + amount
                uses_vibrato = true
              end
            end
          end
        end
      end
    end
  end

  local converter = {}
  function converter.convert(_, segment)
    local data = {
      segment = segment,
      number_of_lines = lines,
      channels = segment.cells,
      effect_columns = uses_vibrato and 2 or 1,
      uses_delay = uses_delay,
    }
    local parts = {}
    for channel = 1, 4 do
      for line, cell in pairs(segment.cells[channel]) do
        parts[#parts + 1] = ('%d:%d=%s,%s,%s,%s,%d,%d'):format(
          channel,
          line,
          cell.note_off and 'off' or tostring(cell.note),
          tostring(cell.instrument),
          tostring(cell.effects[1] and cell.effects[1].amount),
          -- With the effect: 0U and 0D have the same amounts.
          tostring(cell.effects[2] and cell.effects[2].number .. cell.effects[2].amount),
          cell.delay or 0,
          cell.volume or -1
        )
      end
    end
    table.sort(parts)
    data.key = table.concat(parts, ';')
    return data
  end
  return sequence,
    converter,
    lines_per_row,
    { dropped = dropped, merged = merged, on_line = on_line, clamped = clamped, slide_clamped = slide_clamped }
end

---Pattern data of the recording on the row grid: PATTERN_BARS bars per pattern from the grid offset on, a note with
---its phrase and level at every note start, on the line of its position on the grid with the rest as delay
---(`SidGrid`), and a volume without note on the line of every change of the master volume during a note. The pattern
---lines are the grid's, or FINE_LINE_FACTOR times finer when that places more notes exactly on a line or keeps notes
---or volume changes the grid's lines lose (goal: note positions as precise as possible in the pattern itself).
---@param recording SidRecording
---@param played table<SidNote, table>
---@param grid SidRowGrid
---@param report fun(name: string)
---@param source NoteSource|nil the chip (the C64 SID when nil)
---@return table sequence { segments, loop_to, truncated }
---@return table converter with `convert(segment, index)`
---@return integer lines_per_row
function SidWriter.patterns(recording, played, grid, report, source)
  source = source or SID_SOURCE
  local sequence, converter, lines_per_row, stats = build_patterns(recording, played, grid, source, 1)
  local factor = SidWriter.FINE_LINE_FACTOR
  local fine_sequence, fine_converter, fine_lines_per_row, fine_stats =
    build_patterns(recording, played, grid, source, factor)
  local losses = stats.dropped + stats.merged
  local fine_losses = fine_stats.dropped + fine_stats.merged
  -- Finer lines when they lose less, or as much and place more notes exactly on a line (notes between the grid's
  -- lines, e.g. on half rows, would otherwise sit in the delay column); never when they lose more.
  if fine_losses < losses or (fine_losses == losses and fine_stats.on_line > stats.on_line) then
    Util.log(
      '%s: %dx pattern lines (%d instead of %d notes exactly on a line, keeps %d notes and %d volume changes)',
      source.label,
      factor,
      fine_stats.on_line,
      stats.on_line,
      stats.dropped - fine_stats.dropped,
      stats.merged - fine_stats.merged
    )
    sequence, converter, lines_per_row, stats = fine_sequence, fine_converter, fine_lines_per_row, fine_stats
  end
  for _ = 1, stats.dropped do
    report('notes closer than a pattern line (the later one is left out)')
  end
  for _ = 1, stats.clamped do
    report('vibrato speed or depth above F (clamped)')
  end
  for _ = 1, stats.slide_clamped do
    report('pitch slide faster than FF/16 semitones per line (clamped)')
  end
  return sequence, converter, lines_per_row
end

return SidWriter
