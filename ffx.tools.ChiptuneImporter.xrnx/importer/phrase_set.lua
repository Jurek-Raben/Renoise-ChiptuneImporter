-- Shared by the instrument writers (AHX and Future Composer): fitting the phrases into the phrase limit, collecting the
-- samples (state / fine tune pairs) the phrases address, and filling free slots with playable notes.

local NoteUsage = require('ahx.note_usage')
local WaveStates = require('ahx.wave_states')
local ProcessSlicer = require('importer.process_slicer')

local PhraseSet = {}

-- Default instrument volume: four full-scale chip voices easily clip the master otherwise.
PhraseSet.INSTRUMENT_VOLUME_DB = -6

-- An instrument has at most 126 phrases.
local MAX_PHRASES = 126
PhraseSet.MAX_PHRASES = MAX_PHRASES

-- Name prefix of the samples that start the phrases (they have a volume AHDSR of their own, see `ReleaseWriter`).
PhraseSet.START_PREFIX = '[Start] '

-- Fine pitch of the phrases (performance list portamento, period table tuning): 1/16 semitone, coarsened when the
-- waveform state / fine tune pairs do not fit into the 255 addressable samples.
PhraseSet.FINE_STEPS_PER_SEMITONE = 16
PhraseSet.FINE_TUNE_PER_SEMITONE = 128

---Fits the phrases into the phrase limit: the most used variants are kept, and the notes of dropped variants get a
---plain phrase (their triggers play without slide / square offset).
---@param usage AhxInstrumentUsage
---@return AhxInstrumentUsage usage with the kept variants and the needed plain notes
local function fit_phrases(usage)
  for kept = #usage.variants, 0, -1 do
    local notes, seen = {}, {}
    local function add(note)
      if not seen[note] then
        seen[note] = true
        notes[#notes + 1] = note
      end
    end
    for _, note in ipairs(usage.notes) do
      add(note)
    end
    for index = kept + 1, #usage.variants do
      add(usage.variants[index].note)
    end
    if #notes + kept <= MAX_PHRASES then
      table.sort(notes)
      local variants = {}
      for index = 1, kept do
        variants[index] = usage.variants[index]
      end
      return {
        notes = notes,
        variants = variants,
        square_offsets = usage.square_offsets,
        center_note = usage.center_note,
      }
    end
  end
  return usage
end

---True when a phrase switches between samples during the note.
---@param phrases AhxPhraseData[]
---@param variants { data: AhxPhraseData }[]
---@return boolean
local function phrases_switch_samples(phrases, variants)
  local function switches(data)
    local first = nil
    for index = 1, data.number_of_lines do
      local line = data.lines[index]
      if line and line.sample_key then
        first = first or line.sample_key
        if line.sample_key ~= first then
          return true
        end
      end
    end
    return false
  end
  for _, data in ipairs(phrases) do
    if switches(data) then
      return true
    end
  end
  for _, variant in ipairs(variants) do
    if switches(variant.data) then
      return true
    end
  end
  return false
end

---@class AhxSampleKey
---@field key string
---@field state_index integer
---@field fine_index integer
---@field phrase AhxPhraseData first phrase that uses the sample
---@field first boolean copy for the phrase's first line (note start set)
---@field top_note integer highest note the sample is played at (band limit)
---@field locked boolean|nil belongs to the song: phrases added by the fill up do not change its band limit

---@class AhxSampleCollector
---@field keys AhxSampleKey[] distinct sample keys (waveform state + fine tune) in order of first use
---@field by_key table<string, AhxSampleKey>
---@field phrase_number integer
---@field per_phrase boolean every phrase gets samples of its own (Renoise-filter path: a cutoff envelope per note)
---@field separate_first boolean the sample of a phrase's first line is a copy of its own (marked `first`) with the note
---start set (see `ReleaseWriter.write_start`)
---@field per_octave boolean band-limited rendering: one sample per octave of the played note

---Adds the sample keys of a phrase and rewrites the keys of its lines. When a limit is given and the keys exceed it,
---the collector stays as it was and the phrase is unusable (the fill up then discards it).
---@param collector AhxSampleCollector
---@param data AhxPhraseData
---@param limit integer|nil
---@return boolean added
local function collect_phrase(collector, data, limit)
  local keys, by_key = collector.keys, collector.by_key
  local first_new = #keys + 1
  local previous_top_notes = {}
  collector.phrase_number = collector.phrase_number + 1
  local current = nil
  -- A transposed phrase (SID/AY) plays its samples up to `up` semitones higher: the band limit is for the highest of
  -- them, so lower transpositions lose their top harmonics (one sample serves all pitches of the phrase).
  local up = data.transpose and data.transpose.up or 0
  for index = 1, data.number_of_lines do
    local line = data.lines[index]
    if line and line.sample_key then
      local top = line.note + up
      if line.glide and current then
        -- A glide keeps the playing sample (no retrigger).
        line.sample_key = current.key
      else
        if collector.per_phrase then
          line.sample_key = line.state_index .. ':' .. line.fine_index .. '#' .. collector.phrase_number
        end
        if collector.per_octave then
          line.sample_key = line.sample_key .. '@' .. math.floor(top / 12)
        end
        local first = collector.separate_first and index == 1
        if first then
          line.sample_key = line.sample_key .. '|first'
        end
        current = by_key[line.sample_key]
        if not current then
          current = {
            key = line.sample_key,
            state_index = line.state_index,
            fine_index = line.fine_index,
            phrase = data,
            first = first,
            top_note = top,
          }
          by_key[line.sample_key] = current
          keys[#keys + 1] = current
        end
      end
      -- Highest note the sample is played at (band limit).
      if not current.locked then
        previous_top_notes[current] = previous_top_notes[current] or current.top_note
        current.top_note = math.max(current.top_note, top)
      end
    end
  end

  if limit and #keys > limit then
    for index = #keys, first_new, -1 do
      by_key[keys[index].key] = nil
      keys[index] = nil
    end
    for key, top_note in pairs(previous_top_notes) do
      key.top_note = top_note
    end
    return false
  end
  return true
end

---Collects the sample keys of all phrases of the song.
---@param phrases AhxPhraseData[]
---@param variants { data: AhxPhraseData }[]
---@param per_phrase boolean
---@param separate_first boolean
---@param per_octave boolean
---@return AhxSampleCollector
local function collect_sample_keys(phrases, variants, per_phrase, separate_first, per_octave)
  local collector = {
    keys = {},
    by_key = {},
    phrase_number = 0,
    per_phrase = per_phrase,
    separate_first = separate_first,
    per_octave = per_octave,
  }
  for _, data in ipairs(phrases) do
    collect_phrase(collector, data)
  end
  for _, variant in ipairs(variants) do
    collect_phrase(collector, variant.data)
  end
  return collector
end

---Adds playable phrases for the keys the song does not use, from the center note outwards, as long as they fit into the
---free phrase and sample slots. Everything the song needs is already settled and stays as it is: the samples keep their
---indices and band limits, and the fine tune resolution and the note start / crossfade decision do not change. A note
---that does not fit ends its direction, so the playable keys stay without gaps as far as possible.
---A fill note can switch samples although the song's notes do not (the period table is coarser at high notes). It then
---plays without crossfade and note start copies, like the rest of that instrument.
---@param phrases AhxPhraseData[] gets the new phrases and stays sorted by note
---@param variants { data: AhxPhraseData }[]
---@param collector AhxSampleCollector
---@param center_note integer
---@param build fun(note: integer): AhxPhraseData plain phrase of a note
---@return integer added number of new phrases
local function fill_up(phrases, variants, collector, center_note, build)
  local taken = {}
  for _, data in ipairs(phrases) do
    taken[data.note] = true
  end
  for _, key in ipairs(collector.keys) do
    key.locked = true
  end

  local added = 0
  local closed = {}
  for _, note in ipairs(NoteUsage.fill_order(center_note)) do
    if #phrases + #variants >= MAX_PHRASES then
      break
    end
    local direction = note < center_note and 'down' or 'up'
    if not taken[note] and not closed[direction] then
      local data = build(note)
      if collect_phrase(collector, data, WaveStates.MAX_STATES) then
        phrases[#phrases + 1] = data
        added = added + 1
      else
        closed[direction] = true
      end
      ProcessSlicer.step()
    end
  end
  table.sort(phrases, function(a, b)
    return a.note < b.note
  end)
  return added
end

PhraseSet.fit_phrases = fit_phrases
PhraseSet.phrases_switch_samples = phrases_switch_samples
PhraseSet.collect_sample_keys = collect_sample_keys
PhraseSet.fill_up = fill_up

return PhraseSet
