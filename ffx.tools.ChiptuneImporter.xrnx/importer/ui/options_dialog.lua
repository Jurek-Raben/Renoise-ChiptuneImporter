-- Import options dialog, shown before every import. It starts with the saved options; Save stores the current
-- choice (the Save button shows a check mark while the choice equals the saved options). Return imports, Esc cancels.
-- The target BPM starts with the song's own BPM and only applies to this import, so Save ignores it.

local Tables = require('ahx.tables')
local Timing = require('ahx.timing')
local Preferences = require('importer.preferences')
local Widgets = require('importer.ui.widgets')

local OptionsDialog = {}

local POPUP_WIDTH = 160

---@param ms integer
---@return string
local function crossfade_label(ms)
  return ms == 0 and 'off' or ('%d ms'):format(ms)
end

-- Tooltips of the options (English).
local TOOLTIPS = {
  interpolation = 'How Renoise resamples the samples when playing them. None keeps the hard, aliased sound of the '
    .. 'Amiga; Linear, Cubic and Sinc sound smoother.',
  oversample = 'Enables the Oversample option of the samples: Renoise plays them oversampled (band-limited), which '
    .. 'reduces aliasing at high pitches.',
  bit_depth = 'Bit depth of the created samples. The waveforms are 8 bit; 16 and 32 bit keep the smoothed and '
    .. 'band-limited renderings finer.',
  rendering = 'How the waveforms are rendered into the samples. Original: every value repeated like the Amiga (hard '
    .. 'edges). Smoothed: cubic interpolation between the values (rounder edges). Band-limited: rebuilt from '
    .. 'harmonics without aliasing at the played pitch.',
  roll_off = 'Band-limited only: share of the harmonics that fades out softly. 0 % cuts hard (can ring like a '
    .. 'steep resonant filter), higher values sound softer.',
  sample_rate = 'Sample rate of the created samples (multiple of the rate of C-4 in the chosen tuning). Higher rates '
    .. 'give the smoothing room; pitch and timing stay the same.',
  tuning = 'Pitch of the instruments. Amiga PAL: the pitch of a PAL Amiga including the small deviations of its note '
    .. 'table (about 14 to 18 cents below 440 Hz). 440 Hz: every note exactly in tune with A-4 = 440 Hz, to play '
    .. 'along with other Renoise instruments. The tempo stays the same.',
  crossfade = 'Crossfade of the sample switches inside a phrase (pulse width modulation, filter steps). Smooths the '
    .. 'rough, ring-modulation-like sound of fast switches. 0 = off. The note start is never faded in.',
  resolution = "Pattern lines per row of the song. Renoise's vibrato speed follows the lines, so slow songs need more "
    .. 'lines for fast vibratos. Auto picks the smallest resolution that fits all vibratos.',
  resonance = 'Resonance of the Renoise filter for filter sweeps that are played by the Renoise filter instead of '
    .. 'baked into the samples.',
  fill_notes = 'After everything the song needs is created, the free phrase and sample slots of every instrument are '
    .. 'filled with playable notes, from the middle of its used notes outwards. The song itself sounds the same. '
    .. 'Importing takes longer and the song gets bigger. Vibrato, note volume and hard cut stay in the patterns, so '
    .. 'keys played live do not have them.',
  pwm_detune = 'C64 SID: plays pulse width sweeps as two sawtooths, the second one inverted and detuned by a pitch '
    .. 'envelope, instead of one sample per pulse width. The width moves smoothly without sample switches. Notes '
    .. 'with jumps of the width or pulse in several parts keep the samples.',
  target_bpm = "Plays the song at another BPM. The pitch stays; the song and the instruments' modulation (pulse width, "
    .. 'filter, envelopes, vibrato) get faster or slower together. Starts with the BPM of the song and applies to '
    .. 'this import only.',
}

-- Index of the band-limited rendering in Preferences.RENDERINGS.
local BAND_LIMITED = 3

---@param values integer[]
---@param wanted integer
---@return integer index of `wanted` in `values` (1 when missing)
local function index_of(values, wanted)
  for index, value in ipairs(values) do
    if value == wanted then
      return index
    end
  end
  return 1
end

---@class OptionsDialogInfo
---@field title string
---@field subtitle string file and song
---@field song_bpm number BPM of the song's own timing
---@field row_name string what a pattern row is called ('AHX row', 'FC row')
---@field filter boolean the format has filter sweeps for the Renoise filter (shows the filter options)
---@field pwm_detune boolean|nil C64 SID: shows the option for pulse width as detuned sawtooths
---@field subsongs { count: integer, start: integer }|nil songs of the file (1-based start song); a choice when there
---are more than one
---@field row_grid table|nil SID: the found row grid { grid (SidRowGrid), maximum, tempo(grid), describe(grid),
---row_frames(grid), even(row_frames, offset, rows_per_beat, frame_rate), copy(grid), seconds, min_seconds,
---max_seconds (render length), analyze(subsong, done(grid)) } shown and corrected in the dialog

---@param info OptionsDialogInfo
---@param on_import fun(options: AhxImportOptions)
---@param on_cancel fun()|nil
function OptionsDialog.show(info, on_import, on_cancel)
  local vb = renoise.ViewBuilder()
  local options = Preferences.load()
  local song_bpm = info.song_bpm
  local subsong = info.subsongs and info.subsongs.start or nil
  local grid, render_seconds = nil, nil
  if info.row_grid then
    grid = info.row_grid.copy(info.row_grid.grid)
    render_seconds = info.row_grid.seconds
  end
  local function song_bpm_text()
    return ('Song: %g BPM. The pitch stays, the instruments follow the tempo.'):format(song_bpm)
  end
  local target_bpm = song_bpm
  local sections = {}
  local close

  local bit_depth_labels = {}
  for index, value in ipairs(Preferences.BIT_DEPTHS) do
    bit_depth_labels[index] = ('%d bit'):format(value)
  end
  local resolution_labels = {}
  for index, value in ipairs(Preferences.LINES_PER_ROW) do
    if value == 0 then
      resolution_labels[index] = 'Auto (fits the vibrato)'
    else
      resolution_labels[index] = ('%d× (%d line%s per row)'):format(value, value, value == 1 and '' or 's')
    end
  end
  local tuning_labels = {}
  for index, tuning in ipairs(Tables.TUNINGS) do
    tuning_labels[index] = tuning.name
  end

  ---@return string[]
  local function sample_rate_labels()
    local labels = {}
    for index, value in ipairs(Preferences.SAMPLE_RATE_FACTORS) do
      labels[index] = ('%d Hz (%d×)'):format(Tables.TUNINGS[options.tuning].sample_rate * value, value)
    end
    return labels
  end

  local function update_saved_mark()
    local saved = Preferences.is_saved(options)
    -- Heavy check mark in bold: the light one (✓) looked too thin.
    vb.views.save_button.text = saved and '✔ Save' or 'Save'
    vb.views.save_button.font = saved and 'bold' or 'normal'
    -- Nothing to save while the choice equals the saved options.
    vb.views.save_button.active = not saved
  end

  -- The roll-off only applies to band-limited rendering. A disabled slider looks the same as an enabled one, so the
  -- slider and its value are replaced by a note.
  local function update_roll_off()
    local band_limited = options.rendering == BAND_LIMITED
    vb.views.roll_off_slider.active = band_limited
    vb.views.roll_off_slider.visible = band_limited
    vb.views.roll_off_text.visible = band_limited
    vb.views.roll_off_note.visible = not band_limited
  end

  local function cancel()
    close()
    if on_cancel then
      on_cancel()
    end
  end

  local function import()
    close()
    on_import({
      interpolation = options.interpolation,
      oversample = options.oversample,
      bit_depth = options.bit_depth,
      sample_rate_factor = options.sample_rate_factor,
      rendering = options.rendering,
      filter_resonance = options.filter_resonance,
      lines_per_row = options.lines_per_row,
      crossfade_ms = options.crossfade_ms,
      band_limit_roll_off = options.band_limit_roll_off,
      fill_notes = options.fill_notes,
      pwm_detune = options.pwm_detune,
      tuning = options.tuning,
      target_bpm = target_bpm,
      subsong = subsong,
      row_grid = grid and info.row_grid.copy(grid) or nil,
      render_seconds = render_seconds,
    })
  end

  -- The row grid of the song (C64 SID: found before the dialog, can be corrected; only for this import, never saved).
  local function grid_text()
    return info.row_grid.describe(grid)
  end
  -- Row length in whole frames for the value box (rows of fractional length are rounded).
  local function row_length()
    return math.max(1, math.floor(info.row_grid.row_frames(grid) + 0.5))
  end
  -- A new row length or meter changes the song's tempo; the target BPM follows it.
  local function grid_changed()
    vb.views.grid_text.text = grid_text()
    song_bpm = info.row_grid.tempo(grid)
    target_bpm = math.max(Timing.MIN_BPM, math.min(Timing.MAX_BPM, song_bpm))
    vb.views.target_bpm_box.value = target_bpm
    vb.views.song_bpm_text.text = song_bpm_text()
  end

  -- Files with several songs (C64 SID): which one to import (only for this import, never saved).
  local song_items = {}
  if info.subsongs and info.subsongs.count > 1 then
    local labels = {}
    for index = 1, info.subsongs.count do
      labels[index] = index == info.subsongs.start and ('%d (start song)'):format(index) or tostring(index)
    end
    song_items[#song_items + 1] = Widgets.labeled(
      vb,
      'Subtune',
      vb:popup {
        width = POPUP_WIDTH,
        items = labels,
        tooltip = 'The file holds several songs. Each one is imported on its own.',
        value = subsong,
        notifier = function(value)
          subsong = value
          if grid then
            -- The grid of that song (the song plays for a moment, with a small progress dialog).
            info.row_grid.analyze(value, function(found)
              if not found or subsong ~= value then
                return
              end
              grid = info.row_grid.copy(found)
              vb.views.row_frames_box.value = row_length()
              vb.views.rows_per_beat_box.value = grid.rows_per_beat
              grid_changed()
            end)
          end
        end,
      }
    )
  end
  if grid then
    song_items[#song_items + 1] = Widgets.labeled(
      vb,
      'Row length',
      vb:valuebox {
        id = 'row_frames_box',
        width = POPUP_WIDTH,
        min = 1,
        max = info.row_grid.maximum,
        value = row_length(),
        tooltip = 'Frames (calls of the play routine) per pattern row. Found from the note starts of the song; '
          .. 'correct it when the notes do not sit on the rows (a set value makes every row equally long).',
        notifier = function(value)
          -- The box also reports values set by the dialog itself: only a real change replaces the grid.
          if value ~= row_length() then
            grid = info.row_grid.even(value, grid.offset, grid.rows_per_beat, grid.frame_rate)
            grid_changed()
          end
        end,
      }
    )
    song_items[#song_items + 1] = Widgets.labeled(
      vb,
      'Rows per beat',
      vb:valuebox {
        id = 'rows_per_beat_box',
        width = POPUP_WIDTH,
        min = 2,
        max = 8,
        value = grid.rows_per_beat,
        tooltip = 'Pattern rows per beat: 4 for straight sixteenths, 3 for shuffles and triplets. Found from how the '
          .. 'notes repeat; sets the bars, the pattern length and the BPM.',
        notifier = function(value)
          grid.rows_per_beat = value
          grid_changed()
        end,
      }
    )
    song_items[#song_items + 1] = vb:text { id = 'grid_text', text = grid_text(), style = 'disabled' }
    song_items[#song_items + 1] = Widgets.labeled(
      vb,
      'Render length',
      vb:row {
        spacing = 6,
        vb:slider {
          width = POPUP_WIDTH - 40,
          min = info.row_grid.min_seconds,
          max = info.row_grid.max_seconds,
          default = info.row_grid.seconds,
          value = render_seconds,
          tooltip = 'How much of the song is played and imported at most. Longer takes longer to import and gives '
            .. 'more patterns.',
          notifier = function(value)
            render_seconds = math.floor(value + 0.5)
            vb.views.render_length_text.text = ('%d s'):format(render_seconds)
          end,
        },
        vb:text { id = 'render_length_text', text = ('%d s'):format(render_seconds), width = 40 },
      }
    )
  end
  local song_section = vb:column {}
  if #song_items > 0 then
    song_section = Widgets.section(vb, 'Song', song_items, sections)
  end

  local header_view, header = Widgets.header(vb, info.title, info.subtitle)
  local content = vb:column {
    margin = Widgets.MARGIN,
    spacing = Widgets.SPACING,
    header_view,
    song_section,
    Widgets.section(vb, 'Samples', {
      Widgets.labeled(
        vb,
        'Interpolation',
        vb:popup {
          width = POPUP_WIDTH,
          items = Preferences.INTERPOLATIONS,
          tooltip = TOOLTIPS.interpolation,
          value = options.interpolation,
          notifier = function(value)
            options.interpolation = value
            update_saved_mark()
          end,
        }
      ),
      Widgets.labeled(
        vb,
        'Oversample',
        vb:row {
          vb:checkbox {
            tooltip = TOOLTIPS.oversample,
            value = options.oversample,
            notifier = function(value)
              options.oversample = value
              update_saved_mark()
            end,
          },
          vb:text { text = 'oversampled / band-limited playback', style = 'disabled' },
        }
      ),
      Widgets.labeled(
        vb,
        'Resolution',
        vb:popup {
          width = POPUP_WIDTH,
          items = bit_depth_labels,
          tooltip = TOOLTIPS.bit_depth,
          value = index_of(Preferences.BIT_DEPTHS, options.bit_depth),
          notifier = function(value)
            options.bit_depth = Preferences.BIT_DEPTHS[value]
            update_saved_mark()
          end,
        }
      ),
      Widgets.labeled(
        vb,
        'Rendering',
        vb:popup {
          width = POPUP_WIDTH,
          items = Preferences.RENDERINGS,
          tooltip = TOOLTIPS.rendering,
          value = options.rendering,
          notifier = function(value)
            options.rendering = value
            update_roll_off()
            update_saved_mark()
          end,
        }
      ),
      Widgets.labeled(
        vb,
        'Roll-off',
        vb:row {
          spacing = 6,
          vb:slider {
            id = 'roll_off_slider',
            tooltip = TOOLTIPS.roll_off,
            width = POPUP_WIDTH - 40,
            min = 0,
            max = 1,
            default = Preferences.DEFAULT_ROLL_OFF,
            value = options.band_limit_roll_off,
            notifier = function(value)
              options.band_limit_roll_off = value
              vb.views.roll_off_text.text = ('%d %%'):format(math.floor(value * 100 + 0.5))
              update_saved_mark()
            end,
          },
          vb:text {
            id = 'roll_off_text',
            text = ('%d %%'):format(math.floor(options.band_limit_roll_off * 100 + 0.5)),
            width = 40,
          },
          vb:text {
            id = 'roll_off_note',
            text = 'only with Band-limited',
            style = 'disabled',
            width = POPUP_WIDTH,
          },
        }
      ),
      Widgets.labeled(
        vb,
        'Sample rate',
        vb:popup {
          id = 'sample_rate_popup',
          width = POPUP_WIDTH,
          items = sample_rate_labels(),
          tooltip = TOOLTIPS.sample_rate,
          value = index_of(Preferences.SAMPLE_RATE_FACTORS, options.sample_rate_factor),
          notifier = function(value)
            options.sample_rate_factor = Preferences.SAMPLE_RATE_FACTORS[value]
            update_saved_mark()
          end,
        }
      ),
      Widgets.labeled(
        vb,
        'PWM crossfade',
        vb:row {
          spacing = 6,
          vb:slider {
            width = POPUP_WIDTH - 40,
            min = 0,
            max = Preferences.MAX_CROSSFADE_MS,
            tooltip = TOOLTIPS.crossfade,
            default = Preferences.DEFAULT_CROSSFADE_MS,
            value = options.crossfade_ms,
            notifier = function(value)
              options.crossfade_ms = math.floor(value + 0.5)
              vb.views.crossfade_text.text = crossfade_label(options.crossfade_ms)
              update_saved_mark()
            end,
          },
          vb:text {
            id = 'crossfade_text',
            text = crossfade_label(options.crossfade_ms),
            width = 40,
          },
        }
      ),
    }, sections),
    Widgets.section(vb, 'Instruments', {
      Widgets.labeled(
        vb,
        'Tuning',
        vb:popup {
          width = POPUP_WIDTH,
          items = tuning_labels,
          tooltip = TOOLTIPS.tuning,
          value = options.tuning,
          notifier = function(value)
            options.tuning = value
            -- ASSUMPTION: changing the items of a popup keeps its selected index.
            vb.views.sample_rate_popup.items = sample_rate_labels()
            update_saved_mark()
          end,
        }
      ),
      Widgets.labeled(
        vb,
        'Fill up',
        vb:row {
          vb:checkbox {
            tooltip = TOOLTIPS.fill_notes,
            value = options.fill_notes,
            notifier = function(value)
              options.fill_notes = value
              update_saved_mark()
            end,
          },
          vb:text { text = 'with playable notes', style = 'disabled' },
        }
      ),
      -- Last in the list: nil for the formats without it.
      info.pwm_detune and Widgets.labeled(
        vb,
        'Pulse width',
        vb:row {
          vb:checkbox {
            tooltip = TOOLTIPS.pwm_detune,
            value = options.pwm_detune,
            notifier = function(value)
              options.pwm_detune = value
              update_saved_mark()
            end,
          },
          vb:text { text = 'as detuned sawtooths', style = 'disabled' },
        }
      ) or nil,
    }, sections),
    Widgets.section(vb, 'Patterns', {
      Widgets.labeled(
        vb,
        'Target BPM',
        vb:valuebox {
          id = 'target_bpm_box',
          width = POPUP_WIDTH,
          tooltip = TOOLTIPS.target_bpm,
          min = Timing.MIN_BPM,
          max = Timing.MAX_BPM,
          value = target_bpm,
          -- ASSUMPTION: a fractional value is shown and kept as it is (the definitions speak of natural numbers). The
          -- import uses the exact song BPM as long as the box is not changed.
          tostring = function(value)
            return ('%g'):format(value)
          end,
          tonumber = function(text)
            local value = tonumber(text)
            return value and math.max(Timing.MIN_BPM, math.min(Timing.MAX_BPM, value))
          end,
          notifier = function(value)
            target_bpm = value
          end,
        }
      ),
      vb:text {
        id = 'song_bpm_text',
        text = song_bpm_text(),
        style = 'disabled',
      },
      Widgets.labeled(
        vb,
        'Resolution',
        vb:popup {
          width = POPUP_WIDTH,
          items = resolution_labels,
          tooltip = TOOLTIPS.resolution,
          value = index_of(Preferences.LINES_PER_ROW, options.lines_per_row),
          notifier = function(value)
            options.lines_per_row = Preferences.LINES_PER_ROW[value]
            update_saved_mark()
          end,
        }
      ),
      vb:text {
        text = ('Pattern lines per %s. Slow songs need more lines for fast vibratos.'):format(info.row_name),
        style = 'disabled',
      },
    }, sections),
  }
  -- Only formats with filter sweeps for the Renoise filter (AHX) show the filter options.
  if info.filter then
    content:add_child(Widgets.section(vb, 'Filter', {
      Widgets.labeled(
        vb,
        'Resonance',
        vb:row {
          spacing = 6,
          vb:slider {
            width = POPUP_WIDTH - 40,
            min = 0,
            max = Preferences.MAX_FILTER_RESONANCE,
            tooltip = TOOLTIPS.resonance,
            default = Preferences.DEFAULT_FILTER_RESONANCE,
            value = options.filter_resonance,
            notifier = function(value)
              options.filter_resonance = value
              vb.views.resonance_text.text = ('%.3f'):format(value)
              update_saved_mark()
            end,
          },
          vb:text { id = 'resonance_text', text = ('%.3f'):format(options.filter_resonance), width = 40 },
        }
      ),
      vb:text {
        text = 'For filter sweeps played by the Renoise filter.',
        style = 'disabled',
      },
    }, sections))
  end
  local footer = Widgets.footer(vb, {
    Widgets.button(vb, {
      id = 'save_button',
      text = 'Save',
      tooltip = 'Save these options as default (a check mark shows they are saved)',
      notifier = function()
        Preferences.save(options)
        update_saved_mark()
      end,
    }),
    Widgets.button(vb, { text = 'Cancel', tooltip = 'Esc', notifier = cancel }),
    Widgets.button(vb, { text = 'Import', kind = 'primary', tooltip = 'Return', notifier = import }),
  })
  content:add_child(footer)

  update_saved_mark()
  update_roll_off()
  -- The dialog keeps the width it had before update_roll_off hid the wide row, so it is set to the sections' width.
  -- ASSUMPTION: the width of the content column set here lasts until the dialog is shown.
  local width = Widgets.equalize_sections(sections)
  footer.width = width
  Widgets.wrap_header(vb, header, width)
  content.width = width + 2 * Widgets.MARGIN
  close = Widgets.show_dialog('Import Options', content, { ['return'] = import, esc = cancel }, on_cancel)
end

return OptionsDialog
