-- Plays a whole SidMon 1 song on the replayer and records what the conversion needs: the rows as played (every channel
-- reads its own track; all change positions together after the pattern length), the speed of every row, and for every
-- started note its period and volume frame by frame until the channel's next note (bends, held rows, the free-running
-- arpeggio and phase counters and the attack effect change a note: recording them is the exact way).

local Sd1Replayer = require('sd1.replayer')

local Sd1Scan = {}

local MAX_FRAMES = 50 * 60 * 20
local MAX_SEGMENTS = 1000
local MAX_PROFILE_FRAMES = 512
-- The note of the reference period is Renoise C-4.
local REFERENCE_RENOISE_NOTE = 48

---Renoise note of a replayer note.
---@param song Sd1Song
---@param note integer
---@return integer
function Sd1Scan.renoise_note(song, note)
  return math.max(0, math.min(119, REFERENCE_RENOISE_NOTE + note - song.reference_note))
end

---The replayer note of a Renoise note.
---@param song Sd1Song
---@param note integer
---@return integer
function Sd1Scan.replayer_note(song, note)
  return note - REFERENCE_RENOISE_NOTE + song.reference_note
end

---@param song Sd1Song
---@return table recording { segments, loop_to, truncated, initial_speed, triggers }
function Sd1Scan.run(song)
  local player = Sd1Replayer.new_player(song)
  local result = { segments = {}, loop_to = nil, truncated = false, triggers = {} }
  local sounding = {}
  local segment = nil

  for _ = 1, MAX_FRAMES do
    player:process_frame(true)
    if player.row_started then
      if player.position_started or not segment then
        if #result.segments >= MAX_SEGMENTS then
          result.truncated = true
          break
        end
        segment = { position = #result.segments, first_row = 0, last_row = -1, rows = {} }
        result.segments[#result.segments + 1] = segment
      end
      segment.last_row = segment.last_row + 1
      local row_index = segment.last_row
      local row = { tempo = player.speed + 1, master_volume = 1, cells = {} }
      for channel, voice in ipairs(player.voices) do
        local cell = { sample = voice.sample, effect = -1 }
        if voice.triggered then
          local trigger = {
            id = #result.segments .. ':' .. row_index .. ':' .. channel,
            instrument = voice.sample,
            replayer_note = voice.note,
            note = Sd1Scan.renoise_note(song, voice.note),
            periods = {},
            levels = {},
          }
          cell.trigger = trigger
          sounding[channel] = trigger
          result.triggers[#result.triggers + 1] = trigger
        end
        row.cells[channel] = cell
      end
      segment.rows[row_index] = row
      result.initial_speed = result.initial_speed or row.tempo
    end
    if segment then
      for channel = 1, Sd1Replayer.CHANNEL_COUNT do
        local trigger = sounding[channel]
        if trigger and #trigger.periods < MAX_PROFILE_FRAMES then
          local output = player.channels[channel]
          trigger.periods[#trigger.periods + 1] = output.period
          trigger.levels[#trigger.levels + 1] = output.volume
        end
      end
    end
    if player.completed then
      -- The song starts over from its first position.
      result.loop_to = 1
      break
    end
  end
  result.initial_speed = result.initial_speed or song.speed + 1
  return result
end

---All row lengths in frames the song can use (speed + 1 of the start and of every speed effect).
---@param song Sd1Song
---@return integer[]
function Sd1Scan.tempos(song)
  local first = song.speed + 1
  local seen, tempos = { [first] = true }, { first }
  for _, row in pairs(song.patterns) do
    if row.effect == Sd1Replayer.EFFECT_SPEED and row.note ~= 0 and row.note ~= Sd1Replayer.NOTE_HOLD then
      local tempo = row.parameter + 1
      if not seen[tempo] then
        seen[tempo] = true
        tempos[#tempos + 1] = tempo
      end
    end
  end
  return tempos
end

return Sd1Scan
