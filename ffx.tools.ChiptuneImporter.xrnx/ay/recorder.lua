-- Plays a song of an AY file (see `AyFile`) on the emulated Z80 (see `Z80`) and records the AY chip's registers at the
-- end of every frame: a port of ayRecorder.ts of the WaveTableImporter. The machine is the one Game_Music_Emu and
-- Project AY set up: RAM with RET in the first page (the restart vectors), the song's blocks loaded, and a small driver
-- at address 0 that calls the init routine and then, on every interrupt (50 Hz), the play routine:
--
--   active (play address given):  DI; CALL init; loop: IM 1; EI; HALT; CALL play; JR loop
--   passive (no play address):    DI; CALL init; loop: IM 2; EI; HALT; JR loop  (init installs its own interrupt)
--
-- The AY is reached through the ports of the Spectrum 128 (select FFFD, data BFFD) or of the Amstrad CPC (PPI port A
-- F4xx latches the value, port C F6xx with C0 selects the register and 80 writes it). Whichever the player uses first
-- decides the machine and the chip clock (Game_Music_Emu does the same).
--
-- Not in the TypeScript recorder: the recording stops after SILENT_SECONDS of silence once the song was heard (like
-- `SidRecorder`), so jingles and sound effects do not play the whole render length.

local bit = require('bit')

local Z80 = require('ay.z80')

local AyRecorder = {}

local band, bor, rshift = bit.band, bit.bor, bit.rshift

local MEMORY_SIZE = 0x10000
-- The first page holds RET (C9) at every restart vector; up to 3FFF FF (the Spectrum ROM area), the rest 0.
local RESTART_PAGE_END = 0x100
local ROM_END = 0x4000
local RET = 0xc9
local EI = 0xfb
local INTERRUPT_ADDRESS = 0x38
local ACTIVE_DRIVER = { 0xf3, 0xcd, 0, 0, 0xed, 0x56, 0xfb, 0x76, 0xcd, 0, 0, 0x18, 0xf7 }
local PASSIVE_DRIVER = { 0xf3, 0xcd, 0, 0, 0xed, 0x5e, 0xfb, 0x76, 0x18, 0xfa }
local DRIVER_INIT_ADDRESS = 2
local DRIVER_PLAY_ADDRESS = 9
-- I register at the start (Game_Music_Emu).
local START_I_REGISTER = 3

AyRecorder.FRAME_RATE = 50
-- Spectrum 128: 3.5469 MHz CPU, the AY at half of it.
local SPECTRUM_CPU_CLOCK = 3546900
local SPECTRUM_AY_CLOCK = 1773450
-- Amstrad CPC: 4 MHz CPU (about 3.3 MHz with its wait states), the AY at 1 MHz.
local CPC_CPU_CLOCK = 3300000
local CPC_AY_CLOCK = 1000000

-- Port decoding (see the top of the file).
local SPECTRUM_PORT_MASK = 0xfeff
local SPECTRUM_SELECT_PORT = 0xfefd
local SPECTRUM_DATA_PORT = 0xbefd
local CPC_PORT_A = 0xf4
local CPC_PORT_C = 0xf6
local CPC_FUNCTION_MASK = 0xc0
local CPC_SELECT = 0xc0
local CPC_WRITE = 0x80
-- The Spectrum's beeper: any even port.
local BEEPER_PORT_MASK = 0x01

local REGISTER_COUNT = 16
-- Bits each register keeps (0-based register numbers).
local REGISTER_MASKS = {
  [0] = 0xff,
  0x0f,
  0xff,
  0x0f,
  0xff,
  0x0f,
  0x1f,
  0xff,
  0x1f,
  0x1f,
  0x1f,
  0xff,
  0xff,
  0x0f,
  0xff,
  0xff,
}
local REGISTER_MIXER = 7
local REGISTER_AMPLITUDE = 8
local REGISTER_ENVELOPE_LOW = 11
local REGISTER_ENVELOPE_HIGH = 12
local REGISTER_ENVELOPE_SHAPE = 13
-- An envelope step lasts 16 periods of the AY clock / envelope period; a ramp has 16 steps.
local ENVELOPE_STEP_CLOCKS = 16
local ENVELOPE_STEPS = 16
local ENVELOPE_SHAPE_HOLD = 1
local ENVELOPE_SHAPE_ALTERNATE = 2
local ENVELOPE_SHAPE_ATTACK = 4
local ENVELOPE_SHAPE_CONTINUE = 8

-- A song that stays silent this long has ended (see the top of the file).
local SILENT_SECONDS = 5

---@class AyFrame
---@field registers integer[] registers 0..15 (0-based) at the end of the frame
---@field envelope_restarted boolean register 13 was written in the frame: the envelope started again
---@field envelope_level integer level of the envelope (0..15) at the end of the frame
---@field writes integer register writes in the frame

---@class AyRawRecording
---@field song integer 0-based
---@field machine string 'spectrum', 'cpc' or 'unknown'
---@field frame_rate number
---@field ay_clock number
---@field frames AyFrame[] 1-based
---@field beeper_frames integer frames in which the beeper port was written (Spectrum)
---@field overrun_frames integer frames in which the play routine did not return before the next interrupt

---Level of an envelope `elapsed_steps` steps after register 13 was written with `shape`.
---@param shape integer
---@param elapsed_steps integer
---@return integer
function AyRecorder.envelope_level(shape, elapsed_steps)
  local attack = band(shape, ENVELOPE_SHAPE_ATTACK) ~= 0
  if elapsed_steps < ENVELOPE_STEPS then
    return attack and elapsed_steps or ENVELOPE_STEPS - 1 - elapsed_steps
  end
  -- Shapes 0..7 fall to 0 and stay there.
  if band(shape, ENVELOPE_SHAPE_CONTINUE) == 0 then
    return 0
  end
  local alternate = band(shape, ENVELOPE_SHAPE_ALTERNATE) ~= 0
  if band(shape, ENVELOPE_SHAPE_HOLD) ~= 0 then
    return attack ~= alternate and ENVELOPE_STEPS - 1 or 0
  end
  local ramp = math.floor(elapsed_steps / ENVELOPE_STEPS)
  local inside = elapsed_steps % ENVELOPE_STEPS
  local rising = attack ~= (alternate and ramp % 2 == 1)
  return rising and inside or ENVELOPE_STEPS - 1 - inside
end

---Whether a frame can be heard on any channel (a level with tone or noise on, or a repeating envelope): for the end of
---the song.
---@param registers integer[]
---@param envelope_level integer
---@return boolean
local function audible(registers, envelope_level)
  local mixer = registers[REGISTER_MIXER]
  local shape = registers[REGISTER_ENVELOPE_SHAPE]
  -- Shapes 8, 10, 12 and 14 repeat: the buzzer sounds whatever its level at the end of the frame.
  local repeating = band(shape, ENVELOPE_SHAPE_CONTINUE) ~= 0 and band(shape, ENVELOPE_SHAPE_HOLD) == 0
  for channel = 0, 2 do
    local amplitude = registers[REGISTER_AMPLITUDE + channel]
    local envelope_mode = band(amplitude, 0x10) ~= 0
    local level = envelope_mode and envelope_level or band(amplitude, 0x0f)
    local tone = band(mixer, bit.lshift(1, channel)) == 0
    local noise = band(mixer, bit.lshift(8, channel)) == 0
    if (level > 0 and (tone or noise)) or (envelope_mode and repeating) then
      return true
    end
  end
  return false
end

---Plays a song and records its AY registers.
---@param file AyFileData
---@param song_index integer 0-based
---@param seconds number
---@param step fun(message: string|nil)|nil called now and then (keeps Renoise responsive)
---@return AyRawRecording
function AyRecorder.run(file, song_index, seconds, step)
  song_index = math.max(0, math.min(#file.songs - 1, song_index))
  local song = file.songs[song_index + 1]
  local memory = {}
  for address = 0, MEMORY_SIZE - 1 do
    if address < RESTART_PAGE_END then
      memory[address] = RET
    elseif address < ROM_END then
      memory[address] = 0xff
    else
      memory[address] = 0
    end
  end
  local data = file.data
  for _, block in ipairs(song.blocks) do
    for index = 0, block.length - 1 do
      memory[block.address + index] = data:byte(block.offset + index + 1)
    end
  end
  local init_address = song.init_address
  if init_address == 0 and song.blocks[1] then
    init_address = song.blocks[1].address
  end
  local driver = song.interrupt_address ~= 0 and ACTIVE_DRIVER or PASSIVE_DRIVER
  for index, value in ipairs(driver) do
    memory[index - 1] = value
  end
  memory[DRIVER_INIT_ADDRESS] = band(init_address, 0xff)
  memory[DRIVER_INIT_ADDRESS + 1] = rshift(init_address, 8)
  if song.interrupt_address ~= 0 then
    memory[DRIVER_PLAY_ADDRESS] = band(song.interrupt_address, 0xff)
    memory[DRIVER_PLAY_ADDRESS + 1] = rshift(song.interrupt_address, 8)
  end
  memory[INTERRUPT_ADDRESS] = EI

  local registers = {}
  for register = 0, REGISTER_COUNT - 1 do
    registers[register] = 0
  end
  -- Set by the port writes inside the processor's callbacks.
  local machine = 'unknown'
  local selected = 0
  local cpc_latch = 0
  local writes = 0
  -- Both reset at the start of every frame.
  local envelope_restarted, beeper_written
  local envelope_start_cycle = 0

  local function write_register(register, value, cycles)
    if register >= REGISTER_COUNT then
      return
    end
    registers[register] = band(value, REGISTER_MASKS[register])
    writes = writes + 1
    if register == REGISTER_ENVELOPE_SHAPE then
      envelope_restarted = true
      envelope_start_cycle = cycles
    end
  end

  local function input(port)
    if machine ~= 'cpc' and band(port, SPECTRUM_PORT_MASK) == SPECTRUM_SELECT_PORT then
      return registers[selected]
    end
    return 0xff
  end

  local function output(port, value, cycles)
    if machine ~= 'cpc' then
      local masked = band(port, SPECTRUM_PORT_MASK)
      if masked == SPECTRUM_SELECT_PORT then
        machine = 'spectrum'
        selected = band(value, 0x0f)
        return
      end
      if masked == SPECTRUM_DATA_PORT then
        machine = 'spectrum'
        write_register(selected, value, cycles)
        return
      end
    end
    if machine ~= 'spectrum' then
      local high = rshift(port, 8)
      if high == CPC_PORT_A then
        machine = 'cpc'
        cpc_latch = value
        return
      end
      if high == CPC_PORT_C then
        local operation = band(value, CPC_FUNCTION_MASK)
        if operation == CPC_SELECT then
          machine = 'cpc'
          selected = band(cpc_latch, 0x0f)
        elseif operation == CPC_WRITE then
          machine = 'cpc'
          write_register(selected, cpc_latch, cycles)
        end
        return
      end
    end
    if machine ~= 'cpc' and band(port, BEEPER_PORT_MASK) == 0 then
      beeper_written = true
    end
  end

  local cpu = Z80.new(memory, input, output)
  local high, low = song.high_register, song.low_register
  local pair = bor(bit.lshift(high, 8), low)
  cpu.set_registers {
    a = high,
    b = high,
    d = high,
    h = high,
    f = low,
    c = low,
    e = low,
    l = low,
    alternate_af = pair,
    alternate_bc = pair,
    alternate_de = pair,
    alternate_hl = pair,
    ix = pair,
    iy = pair,
    sp = song.stack,
    i = START_I_REGISTER,
    pc = 0,
  }

  local frame_rate = AyRecorder.FRAME_RATE
  local frame_count = math.floor(seconds * frame_rate + 0.5)
  local result = {
    song = song_index,
    machine = 'unknown',
    frame_rate = frame_rate,
    ay_clock = SPECTRUM_AY_CLOCK,
    frames = {},
    beeper_frames = 0,
    overrun_frames = 0,
  }
  -- The budget is set by the Spectrum's clock until the player shows the machine.
  local frame_cycles = SPECTRUM_CPU_CLOCK / frame_rate
  local frame_end = 0
  local heard, silent_frames = false, 0
  for frame = 1, frame_count do
    writes = 0
    envelope_restarted = false
    beeper_written = false
    frame_end = frame_end + frame_cycles
    cpu.run(frame_end)
    -- The init routine may take longer than a frame; the play routine should not.
    if not cpu.halted() and frame > 1 then
      result.overrun_frames = result.overrun_frames + 1
    end
    -- A halted processor only waits for the interrupt.
    if cpu.halted() then
      cpu.set_cycles(math.max(cpu.cycles(), frame_end))
    end
    if machine == 'cpc' then
      frame_cycles = CPC_CPU_CLOCK / frame_rate
    end
    local cpu_clock = machine == 'cpc' and CPC_CPU_CLOCK or SPECTRUM_CPU_CLOCK
    local ay_clock = machine == 'cpc' and CPC_AY_CLOCK or SPECTRUM_AY_CLOCK
    local envelope_period =
      math.max(1, bor(registers[REGISTER_ENVELOPE_LOW], bit.lshift(registers[REGISTER_ENVELOPE_HIGH], 8)))
    local elapsed_clocks = (cpu.cycles() - envelope_start_cycle) * ay_clock / cpu_clock
    local copy = {}
    for register = 0, REGISTER_COUNT - 1 do
      copy[register] = registers[register]
    end
    local envelope_level = AyRecorder.envelope_level(
      registers[REGISTER_ENVELOPE_SHAPE],
      math.floor(elapsed_clocks / (ENVELOPE_STEP_CLOCKS * envelope_period))
    )
    result.frames[frame] = {
      registers = copy,
      envelope_restarted = envelope_restarted,
      envelope_level = envelope_level,
      writes = writes,
    }
    if beeper_written then
      result.beeper_frames = result.beeper_frames + 1
    end
    cpu.interrupt()

    if audible(copy, envelope_level) then
      heard, silent_frames = true, 0
    else
      silent_frames = silent_frames + 1
      if heard and silent_frames > SILENT_SECONDS * frame_rate then
        for index = frame - silent_frames + 1, frame do
          result.frames[index] = nil
        end
        break
      end
    end
    if step and frame % 25 == 0 then
      step(('Playing the song: %d s'):format(math.floor(frame / frame_rate)))
    end
  end
  result.machine = machine
  result.ay_clock = machine == 'cpc' and CPC_AY_CLOCK or SPECTRUM_AY_CLOCK
  return result
end

return AyRecorder
