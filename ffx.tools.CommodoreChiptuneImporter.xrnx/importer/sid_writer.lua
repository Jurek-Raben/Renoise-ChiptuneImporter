-- Turns a SID recording into Renoise instruments and pattern data.
--
-- Every note becomes a phrase from its recorded frames (phase 1): the waveform and pulse width of every frame select a
-- sample (one cycle of the waveform, phase kept across waveform changes like the oscillator), the frequency is the
-- exact pitch, envelope level · master volume the volume. Notes of an instrument with the same frames share a phrase,
-- and a note whose frames start another note's frames plays that note's phrase (the next note cuts it anyway). The
-- patterns follow the song's row grid (`SidGrid`): every note start is a note with its phrase (0Zxx) on the line of its
-- frame, the rest of the frame in the delay column.

local bit = require('bit')

local Tables = require('ahx.tables')
local Timing = require('ahx.timing')
local SidCpu = require('sid.cpu')
local SidWaves = require('sid.waves')
local PaulaWriter = require('importer.paula_writer')
local PhraseSet = require('importer.phrase_set')
local ProcessSlicer = require('importer.process_slicer')
local Util = require('importer.util')

local SidWriter = {}

-- Phrases have at most 512 lines, and the phrase adds one after the frames (the held last frame or a note-off).
local MAX_NOTE_FRAMES = 511
-- Most distinct waveforms (with pulse widths) of one instrument; fine tune and note start copies come on top.
local MAX_WAVES = 96
local MAX_PHRASES = PhraseSet.MAX_PHRASES
-- Rows per pattern.
SidWriter.PATTERN_ROWS = 64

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
---@return table[] frames { state, pitch, volume, restart }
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
    local volume = 0
    if key then
      volume = math.floor(frame.level * 64 / 255 * frame.volume / 15 + 0.5)
    end
    frames[#frames + 1] = {
      state = key,
      pitch = math.max(0, math.min(119, pitch)),
      volume = volume,
      restart = offset == 0,
    }
  end
  return frames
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

---@param longer table[]
---@param shorter table[]
---@return boolean
local function starts_with(longer, shorter)
  if #shorter > #longer then
    return false
  end
  for index, frame in ipairs(shorter) do
    local other = longer[index]
    if other.state ~= frame.state or other.volume ~= frame.volume or math.abs(other.pitch - frame.pitch) > 0.005 then
      return false
    end
  end
  return true
end

---Writes the instruments of a recording into the current song.
---@param recording SidRecording
---@param plan AhxTimingPlan
---@param report fun(name: string)
---@param options AhxImportOptions
---@return table<SidNote, { instrument: integer, phrase: integer, note: integer }> what every note plays
function SidWriter.write_instruments(recording, plan, report, options)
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
  for _, instrument_key in ipairs(order) do
    ProcessSlicer.step(('Instrument %d of %d'):format(number + 1, #order))
    -- Distinct note recordings, longest first; shorter ones that start a longer one share it.
    local recordings = {}
    for _, note in ipairs(groups[instrument_key]) do
      recordings[#recordings + 1] = { note = note, frames = note_frames(recording, note, options.tuning) }
    end
    table.sort(recordings, function(a, b)
      return #a.frames > #b.frames
    end)
    local kept, by_key = {}, {}
    for _, entry in ipairs(recordings) do
      local key = frames_key(entry.frames)
      local shared = by_key[key]
      if not shared then
        for _, candidate in ipairs(kept) do
          if starts_with(candidate.frames, entry.frames) then
            shared = candidate
            break
          end
        end
      end
      if shared then
        shared.uses = shared.uses + 1
        entry.shared = shared
      else
        entry.uses = 1
        kept[#kept + 1] = entry
        by_key[key] = entry
      end
    end
    -- The most used recordings keep a phrase of their own.
    table.sort(kept, function(a, b)
      if a.uses ~= b.uses then
        return a.uses > b.uses
      end
      return a.note.start < b.note.start
    end)
    local dropped = 0
    while #kept > MAX_PHRASES do
      kept[#kept] = nil
      dropped = dropped + 1
    end
    if dropped > 0 then
      report('notes beyond the phrase limit (play the most used phrase of their instrument)')
    end

    local audible = false
    for _, entry in ipairs(kept) do
      for _, frame in ipairs(entry.frames) do
        audible = audible or frame.volume > 0
      end
    end

    if audible then
      number = number + 1
      if number > #rns.instruments then
        rns:insert_instrument_at(number)
      end
      local target = rns.instruments[number]
      local name = ('SID %02d %s'):format(number, instrument_key:sub(1, 4))
      target:clear()
      target.name = name
      target.volume = math.db2lin(PhraseSet.INSTRUMENT_VOLUME_DB)

      -- The states of all kept recordings together, then one view per recording.
      local all_frames, offsets = {}, {}
      for index, entry in ipairs(kept) do
        offsets[index] = #all_frames
        for _, frame in ipairs(entry.frames) do
          all_frames[#all_frames + 1] = frame
        end
      end
      local state_set, thinned = PaulaWriter.collect_states(all_frames, MAX_WAVES, function(frame, index)
        if frame.state == 'noise' then
          return PaulaWriter.noise_state('noise', SidWaves.noise())
        end
        local state = PaulaWriter.wave_state(index, SidWaves.cycle(frame.state))
        state.key = frame.state
        return state
      end)
      if thinned then
        report('waveforms thinned out (more than 96 different waveforms in one instrument)')
      end

      local variants = {}
      for index, entry in ipairs(kept) do
        local frame_states = {}
        for frame_index = 1, #entry.frames do
          frame_states[frame_index] = state_set.frame_states[offsets[index] + frame_index]
        end
        -- The last frame holds: a two-line loop when audible, a note-off when silent (see `PhraseBuilder`).
        entry.simulation = { frames = entry.frames, loop_start = #entry.frames, loop_end = #entry.frames }
        entry.state_view = { states = state_set.states, frame_states = frame_states }
        local first_pitch = entry.frames[1].pitch
        for _, frame in ipairs(entry.frames) do
          if frame.state then
            first_pitch = frame.pitch
            break
          end
        end
        entry.trigger_note = math.max(0, math.min(119, math.floor(first_pitch + 0.5)))
        variants[index] = { key = tostring(index), note = entry.trigger_note, uses = entry.uses, entry = entry }
      end

      local variant_index = PaulaWriter.fill(target, {
        name = name,
        number = number,
        state_set = state_set,
        usage = { notes = {}, variants = variants, square_offsets = {}, center_note = 48 },
        variant_count = #variants,
        plan = plan,
        frames_per_second = Timing.frames_per_second(plan),
        report = report,
        options = instrument_options,
        build_plain = function()
          error('SID instruments have no plain phrases')
        end,
        build_variant = function(variant, fine_steps)
          local entry = variant.entry
          return PaulaWriter.phrase(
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
      })

      local fallback = kept[1]
      for _, entry in ipairs(recordings) do
        local own = entry.shared or entry
        local index = nil
        for kept_index, candidate in ipairs(kept) do
          if candidate == own then
            index = kept_index
            break
          end
        end
        local playing = index and own or fallback
        played[entry.note] = {
          instrument = number,
          phrase = variant_index[tostring(index or 1)],
          note = playing.trigger_note,
        }
      end
    else
      Util.log('SID instrument %s: silent, left out', instrument_key)
    end
  end
  return played
end

---The pattern lines of a row: the fewest lines per row whose length in frames divides the row and is at most 16 ticks
---(Renoise's highest TPL).
---@param row_frames integer
---@return integer lines_per_row
---@return integer line_frames
function SidWriter.lines_per_row(row_frames)
  for lines = 1, row_frames do
    if row_frames % lines == 0 and row_frames / lines <= 16 then
      return lines, row_frames / lines
    end
  end
  return row_frames, 1
end

---Pattern data of the recording on the row grid: PATTERN_ROWS rows per pattern from the grid offset on, a note with
---its phrase at every note start, on the line of its frame with the rest of the frame as delay.
---@param recording SidRecording
---@param played table<SidNote, table>
---@param row_frames integer frames per row
---@param offset integer 0-based frame of the grid
---@param report fun(name: string)
---@return table sequence { segments, loop_to, truncated }
---@return table converter with `convert(segment, index)`
---@return integer lines_per_row
function SidWriter.patterns(recording, played, row_frames, offset, report)
  local lines_per_row, line_frames = SidWriter.lines_per_row(row_frames)
  local lines = SidWriter.PATTERN_ROWS * lines_per_row
  local pattern_frames = lines * line_frames
  local sequence = { segments = {}, loop_to = nil, truncated = false }
  local count = math.max(1, math.ceil((recording.frame_count - offset) / pattern_frames))
  if count > 1000 then
    count = 1000
    sequence.truncated = true
  end
  for index = 1, count do
    sequence.segments[index] = { position = index - 1, first_row = 0, last_row = lines - 1, cells = { {}, {}, {}, {} } }
  end
  local uses_delay = false
  for _, note in ipairs(recording.notes) do
    local target = played[note]
    -- Frames before the grid start go to its first line.
    local frame = math.max(0, note.start - 1 - offset)
    local segment = sequence.segments[math.floor(frame / pattern_frames) + 1]
    if target and target.phrase and segment then
      local in_pattern = frame % pattern_frames
      local line = math.floor(in_pattern / line_frames) + 1
      local delay = math.floor((in_pattern % line_frames) * 256 / line_frames)
      local cells = segment.cells[note.voice]
      if cells[line] then
        report('notes closer than a pattern line (the later one is left out)')
      else
        cells[line] = {
          note = target.note,
          instrument = target.instrument - 1,
          delay = delay > 0 and delay or nil,
          effects = { { number = '0Z', amount = target.phrase } },
        }
        uses_delay = uses_delay or delay > 0
      end
    end
  end

  local converter = {}
  function converter.convert(_, segment)
    local data = {
      segment = segment,
      number_of_lines = lines,
      channels = segment.cells,
      effect_columns = 1,
      uses_delay = uses_delay,
    }
    local parts = {}
    for channel = 1, 4 do
      for line, cell in pairs(segment.cells[channel]) do
        parts[#parts + 1] = ('%d:%d=%d,%d,%d,%d'):format(
          channel,
          line,
          cell.note,
          cell.instrument,
          cell.effects[1].amount,
          cell.delay or 0
        )
      end
    end
    table.sort(parts)
    data.key = table.concat(parts, ';')
    return data
  end
  return sequence, converter, lines_per_row
end

return SidWriter
