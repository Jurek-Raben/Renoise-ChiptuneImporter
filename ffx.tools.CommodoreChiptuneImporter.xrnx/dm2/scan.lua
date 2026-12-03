-- Plays a whole Delta Music 2 song on the replayer and records what the conversion needs: the rows as played (each
-- channel reads its own track; all pass a position of 16 rows together), the speed of every row, the volume limit and
-- master volume, and for every note the pattern's part of its period frame by frame (note + transpose, arpeggio,
-- portamento, pitch bend effects) until the channel's next note. The instrument's own part (vibrato table, its pitch
-- bend) comes from `Dm2Simulator`.

local Dm2Replayer = require('dm2.replayer')

local Dm2Scan = {}

-- Longest playthrough (20 minutes at 50 Hz), for songs that never reach their end.
local MAX_FRAMES = 50 * 60 * 20
-- Renoise allows at most 1000 sequence slots.
local MAX_SEGMENTS = 1000
-- Phrases have at most 512 lines, so longer slides are not recorded.
local MAX_SLIDE_FRAMES = 512

---@class Dm2Cell
---@field note integer row note (0 = none)
---@field sample integer
---@field effect integer -1 = none
---@field parameter integer
---@field transpose integer track transpose of the channel
---@field volume_maximum integer 0..63 after the row
---@field trigger Dm2Trigger|nil

---@class Dm2RowData
---@field tempo integer frames of the row (speed + 1)
---@field master_volume number 0..1 after the row
---@field cells Dm2Cell[] by channel 1..4

---@class Dm2Segment
---@field position integer 0-based position
---@field first_row integer
---@field last_row integer
---@field rows table<integer, Dm2RowData> 0-based

---@class Dm2Trigger
---@field id string `segment index .. ':' .. row .. ':' .. channel`
---@field instrument integer NoteUsage instrument number (0-based DM2 instrument + 1)
---@field period_index integer row note + transpose (period table index)
---@field note integer|nil Renoise note; nil when the note has no period (silent)
---@field slides integer[] pattern period offset per frame from the trigger on, relative to the note's table period
---@field limits integer[] volume limit (effect 5) per frame from the trigger on (the replayer plays min(envelope,
---limit))
---@field unlimited integer the limit that limits nothing

---@class Dm2Recording
---@field segments Dm2Segment[]
---@field loop_to integer|nil
---@field truncated boolean
---@field initial_speed integer frames of the first row
---@field triggers Dm2Trigger[]

---Renoise note of a period table index (index 49 = period 428 = C-4); nil for 0 and below (no period).
---@param index integer
---@return integer|nil
function Dm2Scan.renoise_note(index)
  if index < 1 then
    return nil
  end
  return math.min(index, 72) - 1
end

---@param song Dm2Song
---@return Dm2Recording
function Dm2Scan.run(song)
  local player = Dm2Replayer.new_player(song)
  local result = { segments = {}, loop_to = nil, truncated = false, triggers = {} }
  local sounding = {}
  local segment = nil

  for _ = 1, MAX_FRAMES do
    player:process_frame(true)
    if player.completed then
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
      local row = { tempo = player.speed + 1, master_volume = player.master_volume, cells = {} }
      for channel, voice in ipairs(player.voices) do
        local read = voice.track_length >= 1 and voice.row
        local cell = {
          note = read and read.note or 0,
          sample = read and read.sample or 0,
          effect = read and read.effect or -1,
          parameter = read and read.parameter or 0,
          transpose = voice.step and voice.step.transpose or 0,
          volume_maximum = voice.volume_maximum,
        }
        if cell.note ~= 0 then
          local period_index = cell.note + cell.transpose
          local trigger = {
            id = #result.segments .. ':' .. row_index .. ':' .. channel,
            instrument = cell.sample + 1,
            period_index = period_index,
            note = Dm2Scan.renoise_note(period_index),
            slides = {},
            limits = {},
            unlimited = Dm2Replayer.VOLUME_MAXIMUM,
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
    for channel, voice in ipairs(player.voices) do
      local trigger = sounding[channel]
      if trigger and #trigger.slides < MAX_SLIDE_FRAMES then
        trigger.slides[#trigger.slides + 1] = voice.final_period
          + voice.pattern_bend_period
          - Dm2Replayer.table_period(trigger.period_index)
        trigger.limits[#trigger.limits + 1] = voice.volume_maximum
      end
    end
  end

  -- A loop marker only when every channel has the same track length and restart.
  local length, restart = song.track_lengths[1], song.restarts[1]
  local same = true
  for channel = 2, Dm2Replayer.CHANNEL_COUNT do
    same = same and song.track_lengths[channel] == length and song.restarts[channel] == restart
  end
  if same and player.completed and restart < #result.segments then
    result.loop_to = restart + 1
  end
  result.initial_speed = result.initial_speed or 6
  return result
end

---All row lengths in frames the song can use (speed + 1 of every speed effect and of the start).
---@param song Dm2Song
---@return integer[]
function Dm2Scan.tempos(song)
  local seen, tempos = { [6] = true }, { 6 }
  for index = 0, song.row_count - 1 do
    local row = song.patterns[index]
    if row.effect == Dm2Replayer.EFFECT_SPEED then
      local tempo = row.parameter % 16 + 1
      if not seen[tempo] then
        seen[tempo] = true
        tempos[#tempos + 1] = tempo
      end
    end
  end
  return tempos
end

return Dm2Scan
