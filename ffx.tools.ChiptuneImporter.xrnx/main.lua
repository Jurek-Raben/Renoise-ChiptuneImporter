-- Chiptune Importer: imports AHX/THX (Dexter/Abyss), Future Composer 1.0..1.4, Delta Music 2, SoundMon and
-- SidMon 1 chiptune songs (Amiga), C64 SID songs and AY songs (Amstrad CPC, ZX Spectrum) into Renoise.

-- @build:skip-start
-- Makes Renoise reload the tool whenever one of its files changes (development only).
_AUTO_RELOAD_DEBUG = function()
end
-- @build:skip-end

local Controller = require('importer.controller')

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:AHX Song...',
  invoke = Controller.start,
}

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:Future Composer Song...',
  invoke = Controller.start_fc,
}

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:Delta Music 2 Song...',
  invoke = Controller.start_dm2,
}

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:SoundMon Song...',
  invoke = Controller.start_bp,
}

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:SidMon 1 Song...',
  invoke = Controller.start_sd1,
}

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:C64 SID Song...',
  invoke = Controller.start_sid,
}

renoise.tool():add_menu_entry {
  name = 'Main Menu:File:Import Chiptune Song:AY Song (CPC / Spectrum)...',
  invoke = Controller.start_ay,
}

-- One hook for all formats: the controller recognizes the format by the file header.
renoise.tool():add_file_import_hook {
  category = 'song',
  extensions = Controller.extensions(),
  invoke = Controller.import_file,
}
