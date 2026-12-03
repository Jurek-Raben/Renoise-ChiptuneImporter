-- Plays a whole SoundMon song on the replayer and records what the conversion needs: the rows as played (positions with
-- their jumps; a segment starts with every position), the speed of every row, and for every started note its period
-- offset and volume frame by frame until the channel's next start (arpeggio and vibrato run on counters of the whole
-- song, legato notes, slides and volume options change a running note: recording them is the exact way).

local BpReplayer = require('bp.replayer')

local BpScan = {}

-- Longest playthrough (20 minutes at 50 Hz), for songs that never reach their end.
local MAX_FRAMES = 50 * 60 * 20
-- Renoise allows at most 1000 sequence slots.
local MAX_SEGMENTS = 1000
-- Phrases have at most 512 lines.
local MAX_PROFILE_FRAMES = 512

---@class BpTrigger
---@field id string `segment index .. ':' .. row .. ':' .. channel`
---@field instrument integer 1..15 (NoteUsage instrument number)
---@field note integer Renoise note
---@field replayer_note integer
---@field periods integer[] period offset per frame from the note's table period
---@field levels integer[] channel volume per frame

---Renoise note of a replayer note (note 13 = period 428 = C-4; the table holds notes -35..48).
---@param note integer
---@return integer
function BpScan.renoise_note(note)
  return math.max(0, math.min(BpReplayer.PERIOD_COUNT - 1, note + BpReplayer.NOTE_TO_PERIOD_INDEX))
end

---@param song BpSong
---@return table recording { segments, loop_to, truncated, initial_speed, triggers }
function BpScan.run(song)
  local player = BpReplayer.new_player(song)
  local result = { segments = {}, loop_to = nil, truncated = false, triggers = {} }
  local sounding = {}
  local segment = nil

  for _ = 1, MAX_FRAMES do
    player:process_frame(true)
    if player.completed then
      result.loop_to = player.loop_target and player.loop_target + 1 or nil
      break
    end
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
      local row = { tempo = player.speed, master_volume = 1, cells = {} }
      for channel, voice in ipairs(player.voices) do
        local read = voice.row or {}
        local cell = {
          note = read.note or 0,
          sample = voice.sample,
          -- The pattern converter reports this as the LED filter.
          effect = read.effect == BpReplayer.OPTION_FILTER and 1 or -1,
          parameter = read.parameter or 0,
        }
        if voice.started then
          local trigger = {
            id = #result.segments .. ':' .. row_index .. ':' .. channel,
            instrument = voice.sample,
            replayer_note = voice.note,
            note = BpScan.renoise_note(voice.note),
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
    for channel = 1, BpReplayer.CHANNEL_COUNT do
      local trigger = sounding[channel]
      if trigger and #trigger.periods < MAX_PROFILE_FRAMES then
        local output = player.channels[channel]
        trigger.periods[#trigger.periods + 1] = output.period - BpReplayer.period_of(trigger.replayer_note)
        trigger.levels[#trigger.levels + 1] = output.enabled and output.volume or 0
      end
    end
  end
  result.initial_speed = result.initial_speed or 6
  return result
end

---All row lengths in frames the song can use (the start and every speed option).
---@param song BpSong
---@return integer[]
function BpScan.tempos(song)
  local seen, tempos = { [6] = true }, { 6 }
  for _, row in pairs(song.patterns) do
    if row.effect == 2 and row.parameter > 0 and not seen[row.parameter] then
      seen[row.parameter] = true
      tempos[#tempos + 1] = row.parameter
    end
  end
  return tempos
end

return BpScan
