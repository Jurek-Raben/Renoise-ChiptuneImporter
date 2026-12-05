# Commodore Chiptune Importer

A [Renoise](https://www.renoise.com) tool that imports Commodore chiptune songs as editable Renoise songs. Waveforms
become samples, instrument modulation becomes instrument phrases, and tracks become patterns. The result is a regular
Renoise song with no plugins, which you can edit, remix and play live.

## Supported formats

| Format                         | Platform | File extensions                                  |
| ------------------------------ | -------- | ------------------------------------------------ |
| AHX / THX (revisions 0 and 1)  | Amiga    | `.ahx`, `.thx`                                   |
| Future Composer 1.0–1.4        | Amiga    | `.fc`, `.fc13`, `.fc14`, `.fc3`, `.fc4`, `.smod` |
| Delta Music 2                  | Amiga    | `.dm2`                                           |
| SoundMon (BP SoundMon 1, 2, 3) | Amiga    | `.bp`, `.bp2`, `.bp3`                            |
| SidMon 1                       | Amiga    | `.sd1`, `.sid1`                                  |
| SID (PSID / RSID)              | C64      | `.sid`, `.psid`                                  |

The format is recognized from the file content, not from the extension.

## Requirements

- Renoise 3.5 or newer (Lua API 6.2)
- Windows, macOS or Linux

## Installation

1. Delete the old ai.claude.AHXImporter.xrnx in Renoise tools settings or in the config dir.
2. Download
   [ffx.tools.CommodoreChiptuneImporter.xrnx](https://github.com/Jurek-Raben/Renoise-CommodoreChiptuneImporter/releases/latest/download/ffx.tools.CommodoreChiptuneImporter.xrnx)
   (the [latest release](https://github.com/Jurek-Raben/Renoise-CommodoreChiptuneImporter/releases/latest)).
3. Drag the file onto the Renoise window, or double-click it.

## Usage

- **Menu:** _File → Import AHX Song…_, _Import Future Composer Song…_, _Import Delta Music 2 Song…_,
  _Import SoundMon Song…_, _Import SidMon 1 Song…_ or _Import C64 SID Song…_
- **Drag and drop:** drop a supported file onto Renoise, or open it from the Renoise disk browser.

Every import opens an options dialog first and then creates a **new song**. Renoise asks whether to save the current
one. A progress dialog shows the import, and you can cancel it.

### Import options

The dialog starts with your saved options. _Import_ uses the current choice, and _Save_ stores it as the default.

- **Song:** target BPM (the pitch stays and the whole song gets faster or slower). C64 SID files add:
  - **Subtune:** files with several songs import one at a time.
  - **Row length:** the detected number of frames per pattern row. Correct it if the notes do not sit on the rows.
    Rows may also be detected as a repeating cycle of unequal steps (e.g. 3/3/2 frames or a 7/5 swing). Setting a
    value by hand makes all rows equally long.
  - **Rows per beat:** the detected meter: 4 for straight sixteenths, 3 for shuffles and triplets. It sets the bars,
    the pattern length (four bars) and the BPM.
- **Samples:**
  - **Interpolation:** None / Linear / Cubic / Sinc.
  - **Oversample:** Renoise's oversampling for the samples.
  - **Bit depth:** 8 / 16 / 32 bit.
  - **Sample rate:** 1× / 2× / 4×.
  - **Tuning:** Amiga PAL, or 440 Hz to play along with other instruments.
  - **Rendering:**
    - _Original_: hard and aliased, like Paula.
    - _Smoothed_.
    - _Band-limited_, with an adjustable roll-off.
- **Instruments:**
  - **PWM crossfade:** smooths fast sample switches.
  - **Filter resonance:** for filter sweeps that the Renoise filter plays.
  - **Fill notes:** fills the free phrase slots of every instrument with playable notes, so the instruments can be
    played live.
- **Patterns:** pattern resolution (Auto / 1× / 2× / 4× lines per row).

## Credits

- **AHX:** replayer by Dexter/Abyss, after the JavaScript port by bryc
- **Future Composer, Delta Music 2, SoundMon, SidMon 1:** after the players of Flod JS 2.1 by Christian Corti
  (Neoart)
- **C64 SID:** the 6502 emulation and the envelope after jsSID by Hermit (Mihaly Horvath)

## License

[MIT](LICENSE) © 2026 Jurek Raben
