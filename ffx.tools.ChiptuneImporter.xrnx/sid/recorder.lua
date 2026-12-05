-- Plays a SID song on the emulated machine and records, frame by frame, what each of the three voices of the first SID
-- does: frequency, pulse width, control (waveform, gate, test, ring, sync), envelope settings, the envelope level (in
-- the middle of the frame) and the master volume. Notes start where the gate rises (also off and on within one call
-- of the play routine); a note lasts until the voice's next note. An off and on within one call shortly after the
-- voice's last trigger continues the note: wave tables of drums switch the waveform that way every frame (laxity -
-- ikari intro writes $80 before each step of its snare), which made one note per frame.
--
-- Instruments are grouped by the envelope settings at the note start and the waveforms of the note's first frames
-- (phase 1; the WaveTableImporter traces the table addresses the player reads them from instead).

local bit = require('bit')

local SidCpu = require('sid.cpu')
local SidEnvelope = require('sid.envelope')

local SidRecorder = {}

-- Frames that decide the instrument of a note (their waveforms).
local INSTRUMENT_WAVE_FRAMES = 4
-- An off and on of the gate within one call up to this many frames after the voice's last trigger continues the note.
local RETRIGGER_FRAMES = 2
-- A song that stays silent this long has ended.
local SILENT_SECONDS = 5

---@class SidFrame
---@field frequency integer 16-bit oscillator frequency
---@field pulse_width integer 12-bit
---@field control integer
---@field level integer envelope 0..255
---@field volume integer master volume 0..15

---@class SidNote
---@field voice integer 1..3
---@field start integer 1-based first frame
---@field length integer frames until the voice's next note (or the song end)
---@field instrument string instrument key

---@class SidRecording
---@field frames SidFrame[][] frames[voice][frame]
---@field notes SidNote[] in order of their start
---@field frame_count integer
---@field frame_rate number play routine calls per second
---@field uses table<string, integer> features the conversion does not take: filter, ring, sync, ...

---Plays a song and records it.
---@param data string the file
---@param subsong integer 0-based
---@param max_seconds number
---@param step fun(message: string|nil)|nil called now and then (keeps Renoise responsive)
---@return SidRecording
function SidRecorder.run(data, subsong, max_seconds, step)
  local machine = SidCpu.load(data, subsong)
  local envelopes = { SidEnvelope.new(), SidEnvelope.new(), SidEnvelope.new() }
  local result = { frames = { {}, {}, {} }, notes = {}, frame_count = 0, frame_rate = machine.frame_rate, uses = {} }
  local function use(name)
    result.uses[name] = (result.uses[name] or 0) + 1
  end
  local gates = { false, false, false }
  -- Frame of the last gate rise of each voice (also of the ones that continued a note).
  local triggered = { -math.huge, -math.huge, -math.huge }
  local open_notes = {}
  local heard, silent_frames = false, 0
  local random = 0x1234
  local max_frames = math.floor(max_seconds * machine.frame_rate)

  for frame = 1, max_frames do
    -- What a player may read: the envelope of voice 3 and its oscillator (here a pseudo-random byte).
    random = (random * 75 + 74) % 65537
    if machine.io_visible then
      machine.memory[0xd41b] = random % 256
      machine.memory[0xd41c] = envelopes[3].level
    end
    if not machine:play_frame() then
      use('play routine without end (cut)')
    end
    local cycles = SidCpu.CLOCK / machine.frame_rate

    -- Gate changes within the call, in order.
    local rises = { false, false, false }
    local writes = { {}, {}, {} }
    for _, write in ipairs(machine.sid_writes) do
      local voice = math.floor(write.register / 7) + 1
      writes[voice][#writes[voice] + 1] = write.value
    end

    local volume = bit.band(machine:sid_register(0x18), 0x0f)
    local routing = bit.band(machine:sid_register(0x17), 0x07)
    for voice = 1, 3 do
      local base = (voice - 1) * 7
      local control = machine:sid_register(base + 4)
      local attack_decay = machine:sid_register(base + 5)
      local sustain_release = machine:sid_register(base + 6)
      local envelope = envelopes[voice]
      -- The gate at the end of the previous call: a rise while it was on is an off and on within this call.
      local held = gates[voice]
      for _, value in ipairs(writes[voice]) do
        local gate = bit.band(value, 1) ~= 0
        if gate and not gates[voice] then
          rises[voice] = true
        end
        gates[voice] = gate
        SidEnvelope.set_gate(envelope, gate)
      end
      local gate = bit.band(control, 1) ~= 0
      if gate and not gates[voice] then
        rises[voice] = true
      end
      gates[voice] = gate
      SidEnvelope.set_gate(envelope, gate)
      SidEnvelope.advance(envelope, cycles / 2, attack_decay, sustain_release)
      local level = envelope.level
      SidEnvelope.advance(envelope, cycles / 2, attack_decay, sustain_release)

      result.frames[voice][frame] = {
        frequency = machine:sid_register(base) + machine:sid_register(base + 1) * 256,
        pulse_width = machine:sid_register(base + 2) + bit.band(machine:sid_register(base + 3), 0x0f) * 256,
        control = control,
        attack_decay = attack_decay,
        sustain_release = sustain_release,
        level = level,
        volume = volume,
      }
      if level > 0 and volume > 0 then
        if bit.band(routing, bit.lshift(1, voice - 1)) ~= 0 then
          use('SID filter (not converted)')
        end
        if bit.band(control, 0x04) ~= 0 and bit.band(control, 0x10) ~= 0 then
          use('ring modulation (not converted)')
        end
        if bit.band(control, 0x02) ~= 0 then
          use('oscillator sync (not converted)')
        end
      end

      if rises[voice] then
        if held and frame - triggered[voice] <= RETRIGGER_FRAMES then
          rises[voice] = false
        end
        triggered[voice] = frame
      end
      if rises[voice] then
        local open = open_notes[voice]
        if open then
          open.length = frame - open.start
        end
        local note = { voice = voice, start = frame, length = 0 }
        open_notes[voice] = note
        result.notes[#result.notes + 1] = note
      end
    end
    result.frame_count = frame

    local any = false
    for voice = 1, 3 do
      any = any or (envelopes[voice].level > 0 and volume > 0)
    end
    if any then
      heard, silent_frames = true, 0
    else
      silent_frames = silent_frames + 1
      if heard and silent_frames > SILENT_SECONDS * machine.frame_rate then
        result.frame_count = frame - silent_frames
        break
      end
    end
    if step and frame % 25 == 0 then
      step(('Playing the song: %d s'):format(math.floor(frame / machine.frame_rate)))
    end
  end
  result.frame_rate = machine.frame_rate

  -- Lengths of the last notes, and the instrument of every note.
  for _, note in ipairs(result.notes) do
    if note.length == 0 then
      note.length = math.max(1, result.frame_count - note.start + 1)
    end
    local voice_frames = result.frames[note.voice]
    local first = voice_frames[note.start]
    local waves = {}
    for offset = 0, math.min(INSTRUMENT_WAVE_FRAMES, note.length) - 1 do
      waves[#waves + 1] = bit.band(voice_frames[note.start + offset].control, 0xfe)
    end
    note.instrument = ('%02X%02X:%s'):format(first.attack_decay, first.sustain_release, table.concat(waves, ','))
  end
  -- Notes that start after the end (the silence was cut off) are dropped.
  local kept = {}
  for _, note in ipairs(result.notes) do
    if note.start <= result.frame_count then
      note.length = math.min(note.length, result.frame_count - note.start + 1)
      kept[#kept + 1] = note
    end
  end
  result.notes = kept
  return result
end

return SidRecorder
