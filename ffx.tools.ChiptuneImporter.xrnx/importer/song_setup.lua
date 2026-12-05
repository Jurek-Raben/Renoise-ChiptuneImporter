-- Prepares a fresh song for the import: one sequencer track per voice (four Amiga channels, three SID voices), no send
-- tracks, one empty instrument (reused as the first instrument) and an empty sequence.

local Util = require('importer.util')

local SongSetup = {}

-- Limiter on the master, so four full-scale chip voices do not clip.
local MAXIMIZER_THRESHOLD = '-0.5 dB'

-- Amiga channel layout L R R L, softened to 75 % stereo separation.
local PANNING = { 0.25, 0.75, 0.75, 0.25 }
-- The three SID voices (the C64 is mono): left, middle, right, gently (30 %, the channel pan strength of the
-- WaveTableImporter).
local SID_PANNING = { 0.35, 0.5, 0.65 }
local CENTER = 0.5

local CHANNEL_COUNT = 4

---@param rns renoise.Song
---@param track_prefix string
---@param channel_count integer
local function setup_tracks(rns, track_prefix, channel_count)
  -- Remove send and group tracks, then trim/extend the sequencer tracks to the channel count.
  for index = #rns.tracks, 1, -1 do
    local track_type = rns.tracks[index].type
    if track_type == renoise.Track.TRACK_TYPE_SEND or track_type == renoise.Track.TRACK_TYPE_GROUP then
      rns:delete_track_at(index)
    end
  end
  while rns.sequencer_track_count > channel_count do
    rns:delete_track_at(rns.sequencer_track_count)
  end
  while rns.sequencer_track_count < channel_count do
    rns:insert_track_at(rns.sequencer_track_count + 1)
  end

  for channel = 1, channel_count do
    local track = rns.tracks[channel]
    track.name = ('%s %d'):format(track_prefix, channel)
    local panning = channel_count == CHANNEL_COUNT and PANNING or (channel_count == 3 and SID_PANNING or {})
    track.prefx_panning.value = panning[channel] or CENTER
    track.volume_column_visible = true
  end
end

---@param rns renoise.Song
local function setup_instruments(rns)
  while #rns.instruments > 1 do
    rns:delete_instrument_at(#rns.instruments)
  end
  rns.instruments[1]:clear()
end

---@param rns renoise.Song
local function setup_sequence(rns)
  local sequencer = rns.sequencer
  while #sequencer.pattern_sequence > 1 do
    sequencer:delete_sequence_at(#sequencer.pattern_sequence)
  end
  rns.patterns[sequencer.pattern_sequence[1]]:clear()
end

---Adds a Maximizer to the master track. Failures are logged, not fatal.
---@param rns renoise.Song
local function setup_master(rns)
  local master = rns.tracks[rns.sequencer_track_count + 1]
  local path = nil
  for _, candidate in ipairs(master.available_devices) do
    if candidate:find('Maximizer', 1, true) then
      path = candidate
      break
    end
  end
  if not path then
    Util.log('Master: no Maximizer device available')
    return
  end

  local maximizer = master:insert_device_at(path, #master.devices + 1)
  local ok, message = pcall(function()
    -- ASSUMPTION: the threshold accepts a value string in dB.
    Util.parameter(maximizer, 'Threshold').value_string = MAXIMIZER_THRESHOLD
  end)
  if ok then
    Util.log('Master: Maximizer -> %s', Util.describe_parameters(maximizer))
  else
    Util.log('Master: Maximizer threshold not set: %s (%s)', tostring(message), Util.describe_parameters(maximizer))
  end
end

---Normalizes the current song.
---@param track_prefix string|nil name of the tracks before the channel number (default 'AHX')
---@param channel_count integer|nil number of tracks (default 4, the Amiga channels; 3 for the SID voices)
function SongSetup.prepare(track_prefix, channel_count)
  local rns = renoise.song()
  setup_tracks(rns, track_prefix or 'AHX', channel_count or CHANNEL_COUNT)
  setup_master(rns)
  setup_instruments(rns)
  setup_sequence(rns)
end

SongSetup.CHANNEL_COUNT = CHANNEL_COUNT

---Number of sequencer tracks of the prepared song (the channels the patterns are written to).
---@return integer
function SongSetup.channel_count()
  return math.min(CHANNEL_COUNT, renoise.song().sequencer_track_count)
end

return SongSetup
