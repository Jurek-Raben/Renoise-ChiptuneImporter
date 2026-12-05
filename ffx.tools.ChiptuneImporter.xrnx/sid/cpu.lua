-- C64 machine for SID songs: a 6502 processor with 64 KB of memory that loads a PSID/RSID file and runs its init and
-- play routines, so the SID registers can be read after every call of the play routine. No sound is produced.
--
-- The processor is a port of the CPU function of jsSID by Hermit (Mihaly Horvath), in the version of the mixstation
-- project (shared/tracker-pack/sid, copied to the WaveTableImporter as src/shared/sid/sidEngine.ts), with its
-- additions: RAM under the I/O area ($D000-$DFFF) when a player banks the I/O out, the end of an interrupt routine
-- through the KERNAL ($EA31/$EA81), CIA timer speeds and the SID mirrors $D420-$D7FF. Decimal mode is not emulated
-- (neither by jsSID). The play routine runs to its end at once (jsSID spreads it over the samples of the frame).

local bit = require('bit')

local SidCpu = {}

local band, bor, bxor, rshift, lshift = bit.band, bit.bor, bit.bxor, bit.rshift, bit.lshift

-- PAL processor clock (Hz) and screen rate.
SidCpu.CLOCK = 985248
SidCpu.FRAME_RATE = 50
local INIT_TIMEOUT = 100000
-- Most instructions of one call of the play routine (a routine that never returns is cut there).
local PLAY_TIMEOUT = 200000

local FLAGS_W = { [0] = 0x01, 0x21, 0x04, 0x24, 0x00, 0x40, 0x08, 0x28 }
local BRANCH_FLAG = { [0] = 0x80, 0x40, 0x01, 0x02 }

---A memory byte (addresses wrap at 64 KB).
---@param m table<integer, integer>
---@param address integer
---@return integer
local function read(m, address)
  return m[band(address, 0xffff)] or 0
end

---@param value boolean
---@return integer
local function b2i(value)
  return value and 1 or 0
end

---@class SidHeader
---@field format string 'PSID' or 'RSID'
---@field version integer
---@field title string
---@field author string
---@field released string
---@field songs integer
---@field start_song integer 1-based
---@field sid_count integer

---@param data string
---@param offset integer 0-based
---@return string
local function header_text(data, offset)
  local text = data:sub(offset + 1, offset + 32)
  text = text:gsub('%z.*$', '')
  return (text:gsub('^%s+', ''):gsub('%s+$', ''))
end

---Whether the data is a SID file.
---@param data string
---@return boolean
function SidCpu.is_sid(data)
  local magic = data:sub(1, 4)
  return #data >= 0x76 and (magic == 'PSID' or magic == 'RSID')
end

---Reads the header of a SID file.
---@param data string
---@return SidHeader|nil
---@return string|nil error
function SidCpu.parse_header(data)
  if not SidCpu.is_sid(data) then
    return nil, 'Not a SID file ("PSID"/"RSID" signature missing)'
  end
  local function word(offset)
    return data:byte(offset + 1) * 256 + data:byte(offset + 2)
  end
  local header = {
    format = data:sub(1, 4),
    version = word(4),
    songs = math.max(1, word(0x0e)),
    start_song = math.max(1, word(0x10)),
    title = header_text(data, 0x16),
    author = header_text(data, 0x36),
    released = header_text(data, 0x56),
    sid_count = 1,
  }
  if #data > 0x7b then
    local second, third = data:byte(0x7b), data:byte(0x7c)
    local function valid(value)
      return value >= 0x42 and (value < 0x80 or value >= 0xe0)
    end
    header.sid_count = 1 + b2i(valid(second)) + b2i(valid(third))
  end
  return header
end

---@class SidMachine
local Machine = {}
Machine.__index = Machine

---Loads a song and runs the init routine of a subsong.
---@param data string the file
---@param subsong integer 0-based
---@return SidMachine
function SidCpu.load(data, subsong)
  local self = setmetatable({}, Machine)
  local bytes = {}
  for index = 1, #data do
    bytes[index - 1] = data:byte(index)
  end
  local memory = {}
  for index = 0, 0xffff do
    memory[index] = 0
  end
  self.memory = memory
  self.hidden_io = {}
  self.io_visible = true
  self.timer_mode = {}

  local offset = bytes[7]
  local load_address
  if bytes[8] + bytes[9] ~= 0 then
    load_address = bytes[8] * 256 + bytes[9]
  else
    load_address = bytes[offset + 1] * 256 + bytes[offset]
  end
  for index = 0, 31 do
    self.timer_mode[31 - index] = band(bytes[0x12 + rshift(index, 3)] or 0, lshift(1, 7 - index % 8))
  end
  for index = offset + 2, #data - 1 do
    local address = load_address + index - (offset + 2)
    if address <= 0xffff then
      memory[address] = bytes[index]
    end
  end
  local init_address = load_address
  if bytes[0xa] + bytes[0xb] ~= 0 then
    init_address = bytes[0xa] * 256 + bytes[0xb]
  end
  local play_address = bytes[0xc] * 256 + bytes[0xd]
  -- What the file loads into $D000-$DFFF is also the RAM below the I/O.
  for index = 0, 0xfff do
    self.hidden_io[index] = memory[0xd000 + index]
  end
  for index = 0xd400, 0xd7ff do
    memory[index] = 0
  end
  for index = 0xde00, 0xdfff do
    memory[index] = 0
  end

  self.subsong = subsong
  self.sid_writes = {}
  self:reset_cpu(init_address)
  self.A = subsong
  memory[1] = 0x37
  memory[0xdc05] = 0
  for _ = 0, INIT_TIMEOUT do
    local finished = self:step()
    self:follow_banking()
    if finished ~= 0 then
      break
    end
  end

  local timer = (subsong < 32 and self.timer_mode[subsong] or 0) ~= 0
  if timer or memory[0xdc05] ~= 0 then
    if memory[0xdc05] == 0 then
      memory[0xdc04] = 0x24
      memory[0xdc05] = 0x40
    end
    self.frame_rate = SidCpu.CLOCK / (memory[0xdc04] + memory[0xdc05] * 256)
  else
    self.frame_rate = SidCpu.FRAME_RATE
  end

  if play_address == 0 then
    if band(memory[1], 3) < 2 then
      play_address = memory[0xfffe] + memory[0xffff] * 256
    else
      play_address = memory[0x314] + memory[0x315] * 256
    end
  elseif play_address >= 0xe000 and memory[1] == 0x37 then
    memory[1] = 0x35
  end
  self.play_address = play_address
  return self
end

---@param address integer
function Machine:reset_cpu(address)
  self.PC = address
  self.A = 0
  self.X = 0
  self.Y = 0
  self.ST = 0
  self.SP = 0xff
  self.T = 0
  self.addr = 0
  self.cycles = 0
  self.store_address = 0
end

---When the processor port banks the I/O in or out ($01 & 3: 0 = RAM only), $D000-$DFFF is swapped with the hidden RAM.
function Machine:follow_banking()
  local visible = band(self.memory[1], 3) ~= 0
  if visible == self.io_visible then
    return
  end
  local memory, hidden = self.memory, self.hidden_io
  self.io_visible = visible
  for index = 0, 0xfff do
    local value = memory[0xd000 + index]
    memory[0xd000 + index] = hidden[index]
    hidden[index] = value
  end
end

---A register of the SID ($D400 + register), also while the player has banked the I/O out.
---@param register integer
---@return integer
function Machine:sid_register(register)
  if self.io_visible then
    return self.memory[0xd400 + register]
  end
  return self.hidden_io[0x400 + register]
end

---One call of the play routine. Writes to the voice control registers are collected in `sid_writes` (in order), so
---gate changes within the call are not lost.
---@return boolean finished the routine returned (false: cut after PLAY_TIMEOUT instructions)
function Machine:play_frame()
  local memory = self.memory
  self.PC = self.play_address
  self.SP = 0xff
  self.sid_writes = {}
  for _ = 1, PLAY_TIMEOUT do
    local previous_pc = self.PC
    if self:step() >= 0xfe then
      return true
    end
    self:follow_banking()
    if band(memory[1], 3) > 1 and previous_pc < 0xe000 and (self.PC == 0xea31 or self.PC == 0xea81) then
      return true
    end
    local addr = self.addr
    if (addr == 0xdc05 or addr == 0xdc04) and band(memory[1], 3) ~= 0 and (self.timer_mode[self.subsong] or 0) ~= 0 then
      local timer = memory[0xdc04] + memory[0xdc05] * 256
      if timer > 0 then
        self.frame_rate = SidCpu.CLOCK / timer
      end
    end
    local store = self.store_address
    if store >= 0xd400 and store < 0xd800 and band(memory[1], 3) ~= 0 then
      local register = band(store, 0x1f)
      if store >= 0xd420 then
        -- The SID mirrors: the chip sees the write at $D400 + register.
        memory[0xd400 + register] = memory[store]
      end
      if register == 4 or register == 11 or register == 18 then
        self.sid_writes[#self.sid_writes + 1] = { register = register, value = memory[store] }
      end
    end
  end
  return false
end

---Executes one instruction. Returns 0xfe for an RTI and 0xff for an RTS with an empty stack (the routine has ended).
---@return integer
function Machine:step()
  local m = self.memory
  local IR = m[self.PC]
  self.cycles = 2
  self.store_address = 0
  local PC = self.PC
  local A, X, Y, ST, SP = self.A, self.X, self.Y, self.ST, self.SP
  local addr, T = self.addr, self.T

  if band(IR, 1) ~= 0 then
    local mode = band(IR, 0x1f)
    if mode == 1 or mode == 3 then
      PC = PC + 1
      addr = read(m, read(m, PC) + X) + read(m, read(m, PC) + X + 1) * 256
    elseif mode == 0x11 or mode == 0x13 then
      PC = PC + 1
      addr = read(m, read(m, PC)) + read(m, read(m, PC) + 1) * 256 + Y
    elseif mode == 0x19 or mode == 0x1f then
      addr = read(m, PC + 1) + read(m, PC + 2) * 256 + Y
      PC = PC + 2
    elseif mode == 0x1d then
      addr = read(m, PC + 1) + read(m, PC + 2) * 256 + X
      PC = PC + 2
    elseif mode == 0xd or mode == 0xf then
      addr = read(m, PC + 1) + read(m, PC + 2) * 256
      PC = PC + 2
    elseif mode == 0x15 then
      PC = PC + 1
      addr = read(m, PC) + X
    elseif mode == 5 or mode == 7 then
      PC = PC + 1
      addr = read(m, PC)
    elseif mode == 0x17 then
      PC = PC + 1
      addr = read(m, PC) + Y
    elseif mode == 9 or mode == 0xb then
      PC = PC + 1
      addr = PC
    end
    addr = band(addr, 0xffff)
    local value = m[addr]
    local op = band(IR, 0xe0)
    if op == 0x60 then
      T = A
      A = A + value + band(ST, 1)
      ST = band(ST, 20)
      ST = bor(ST, band(A, 128), b2i(A > 255))
      A = band(A, 0xff)
      local overflow = 0
      if band(bxor(T, value), 0x80) == 0 then
        overflow = band(bxor(T, A), 0x80)
      end
      ST = bor(ST, lshift(b2i(A == 0), 1), rshift(overflow, 1))
    elseif op == 0xe0 then
      T = A
      A = A - value - b2i(band(ST, 1) == 0)
      ST = band(ST, 20)
      ST = bor(ST, band(A, 128), b2i(A >= 0))
      A = band(A, 0xff)
      local overflow = 0
      if band(bxor(T, value), 0x80) ~= 0 then
        overflow = band(bxor(T, A), 0x80)
      end
      ST = bor(ST, lshift(b2i(A == 0), 1), rshift(overflow, 1))
    elseif op == 0xc0 then
      T = A - value
      ST = band(ST, 124)
      ST = bor(ST, lshift(b2i(band(T, 0xff) == 0), 1), band(T, 128), b2i(T >= 0))
    elseif op == 0x00 then
      A = bor(A, value)
      ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
    elseif op == 0x20 then
      A = band(A, value)
      ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
    elseif op == 0x40 then
      A = bxor(A, value)
      ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
    elseif op == 0xa0 then
      A = value
      ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
      if band(IR, 3) == 3 then
        X = A
      end
    elseif op == 0x80 then
      m[addr] = band(A, band(IR, 3) == 3 and X or 0xff)
      self.store_address = addr
    end
  elseif band(IR, 2) ~= 0 then
    local mode = band(IR, 0x1f)
    if mode == 0x1e then
      addr = read(m, PC + 1) + read(m, PC + 2) * 256 + (band(IR, 0xc0) ~= 0x80 and X or Y)
      PC = PC + 2
      self.cycles = 5
    elseif mode == 0xe then
      addr = read(m, PC + 1) + read(m, PC + 2) * 256
      PC = PC + 2
      self.cycles = 4
    elseif mode == 0x16 then
      PC = PC + 1
      addr = read(m, PC) + (band(IR, 0xc0) ~= 0x80 and X or Y)
      self.cycles = 4
    elseif mode == 6 then
      PC = PC + 1
      addr = read(m, PC)
      self.cycles = 3
    elseif mode == 2 then
      PC = PC + 1
      addr = PC
    end
    addr = band(addr, 0xffff)
    local op = band(IR, 0xe0)
    if op == 0x00 or op == 0x20 then
      -- ASL clears the carry beforehand, ROL does not.
      if op == 0x00 then
        ST = band(ST, 0xfe)
      end
      if band(IR, 0xf) == 0xa then
        A = lshift(A, 1) + band(ST, 1)
        ST = bor(band(ST, 60), band(A, 128), b2i(A > 255))
        A = band(A, 0xff)
        ST = bor(ST, lshift(b2i(A == 0), 1))
      else
        T = lshift(m[addr], 1) + band(ST, 1)
        ST = bor(band(ST, 60), band(T, 128), b2i(T > 255))
        T = band(T, 0xff)
        ST = bor(ST, lshift(b2i(T == 0), 1))
        m[addr] = T
      end
    elseif op == 0x40 or op == 0x60 then
      -- LSR clears the carry beforehand, ROR does not.
      if op == 0x40 then
        ST = band(ST, 0xfe)
      end
      if band(IR, 0xf) == 0xa then
        T = A
        A = rshift(A, 1) + band(ST, 1) * 128
        ST = bor(band(ST, 60), band(A, 128), band(T, 1))
        A = band(A, 0xff)
        ST = bor(ST, lshift(b2i(A == 0), 1))
      else
        T = rshift(m[addr], 1) + band(ST, 1) * 128
        ST = bor(band(ST, 60), band(T, 128), band(m[addr], 1))
        T = band(T, 0xff)
        ST = bor(ST, lshift(b2i(T == 0), 1))
        m[addr] = T
      end
    elseif op == 0xc0 then
      if band(IR, 4) ~= 0 then
        m[addr] = band(m[addr] - 1, 0xff)
        ST = bor(band(ST, 125), lshift(b2i(m[addr] == 0), 1), band(m[addr], 128))
      else
        X = band(X - 1, 0xff)
        ST = bor(band(ST, 125), lshift(b2i(X == 0), 1), band(X, 128))
      end
    elseif op == 0xa0 then
      local flags = true
      if band(IR, 0xf) ~= 0xa then
        X = m[addr]
      elseif band(IR, 0x10) ~= 0 then
        X = SP
        flags = false
      else
        X = A
      end
      if flags then
        ST = bor(band(ST, 125), lshift(b2i(X == 0), 1), band(X, 128))
      end
    elseif op == 0x80 then
      if band(IR, 4) ~= 0 then
        m[addr] = X
        self.store_address = addr
      elseif band(IR, 0x10) ~= 0 then
        SP = X
      else
        A = X
        ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
      end
    elseif op == 0xe0 then
      if band(IR, 4) ~= 0 then
        m[addr] = band(m[addr] + 1, 0xff)
        ST = bor(band(ST, 125), lshift(b2i(m[addr] == 0), 1), band(m[addr], 128))
      end
    end
  elseif band(IR, 0xc) == 8 then
    local op = band(IR, 0xf0)
    if op == 0x60 then
      SP = band(SP + 1, 0xff)
      A = m[0x100 + SP]
      ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
    elseif op == 0xc0 then
      Y = band(Y + 1, 0xff)
      ST = bor(band(ST, 125), lshift(b2i(Y == 0), 1), band(Y, 128))
    elseif op == 0xe0 then
      X = band(X + 1, 0xff)
      ST = bor(band(ST, 125), lshift(b2i(X == 0), 1), band(X, 128))
    elseif op == 0x80 then
      Y = band(Y - 1, 0xff)
      ST = bor(band(ST, 125), lshift(b2i(Y == 0), 1), band(Y, 128))
    elseif op == 0x00 then
      m[0x100 + SP] = band(ST, 0xff)
      SP = band(SP - 1, 0xff)
    elseif op == 0x20 then
      SP = band(SP + 1, 0xff)
      ST = m[0x100 + SP]
    elseif op == 0x40 then
      m[0x100 + SP] = A
      SP = band(SP - 1, 0xff)
    elseif op == 0x90 then
      A = Y
      ST = bor(band(ST, 125), lshift(b2i(A == 0), 1), band(A, 128))
    elseif op == 0xa0 then
      Y = A
      ST = bor(band(ST, 125), lshift(b2i(Y == 0), 1), band(Y, 128))
    else
      local flags = FLAGS_W[rshift(IR, 5)]
      if band(flags, 0x20) ~= 0 then
        ST = bor(ST, band(flags, 0xdf))
      else
        ST = band(ST, 255 - band(flags, 0xdf))
      end
    end
  else
    if band(IR, 0x1f) == 0x10 then
      PC = PC + 1
      T = read(m, PC)
      if band(T, 0x80) ~= 0 then
        T = T - 0x100
      end
      local set = band(ST, BRANCH_FLAG[rshift(IR, 6)]) ~= 0
      if (band(IR, 0x20) ~= 0) == set then
        PC = PC + T
        self.cycles = 3
      end
    else
      local mode = band(IR, 0x1f)
      if mode == 0 then
        PC = PC + 1
        addr = PC
      elseif mode == 0x1c then
        addr = read(m, PC + 1) + read(m, PC + 2) * 256 + X
        PC = PC + 2
      elseif mode == 0xc then
        addr = read(m, PC + 1) + read(m, PC + 2) * 256
        PC = PC + 2
      elseif mode == 0x14 then
        PC = PC + 1
        addr = read(m, PC) + X
      elseif mode == 4 then
        PC = PC + 1
        addr = read(m, PC)
      end
      addr = band(addr, 0xffff)
      local op = band(IR, 0xe0)
      if op == 0x00 then
        -- BRK
        m[0x100 + SP] = PC % 256
        SP = band(SP - 1, 0xff)
        m[0x100 + SP] = band(math.floor(PC / 256), 0xff)
        SP = band(SP - 1, 0xff)
        m[0x100 + SP] = band(ST, 0xff)
        SP = band(SP - 1, 0xff)
        PC = m[0xfffe] + m[0xffff] * 256 - 1
        self.cycles = 7
      elseif op == 0x20 then
        if band(IR, 0xf) ~= 0 then
          -- BIT
          ST = bor(band(ST, 0x3d), band(m[addr], 0xc0), lshift(b2i(band(A, m[addr]) == 0), 1))
        else
          -- JSR
          m[0x100 + SP] = (PC + 2) % 256
          SP = band(SP - 1, 0xff)
          m[0x100 + SP] = band(math.floor((PC + 2) / 256), 0xff)
          SP = band(SP - 1, 0xff)
          PC = m[addr] + read(m, addr + 1) * 256 - 1
          self.cycles = 6
        end
      elseif op == 0x40 then
        if band(IR, 0xf) ~= 0 then
          PC = addr - 1
          self.cycles = 3
        else
          -- RTI
          if SP >= 0xff then
            self:store_state(PC, A, X, Y, ST, SP, addr, T)
            return 0xfe
          end
          SP = band(SP + 1, 0xff)
          ST = m[0x100 + SP]
          SP = band(SP + 1, 0xff)
          T = m[0x100 + SP]
          SP = band(SP + 1, 0xff)
          PC = m[0x100 + SP] + T * 256 - 1
          self.cycles = 6
        end
      elseif op == 0x60 then
        if band(IR, 0xf) ~= 0 then
          PC = m[addr] + read(m, addr + 1) * 256 - 1
          self.cycles = 5
        else
          -- RTS
          if SP >= 0xff then
            self:store_state(PC, A, X, Y, ST, SP, addr, T)
            return 0xff
          end
          SP = band(SP + 1, 0xff)
          T = m[0x100 + SP]
          SP = band(SP + 1, 0xff)
          PC = m[0x100 + SP] + T * 256 - 1
          self.cycles = 6
        end
      elseif op == 0xc0 then
        T = Y - m[addr]
        ST = bor(band(ST, 124), lshift(b2i(band(T, 0xff) == 0), 1), band(T, 128), b2i(T >= 0))
      elseif op == 0xe0 then
        T = X - m[addr]
        ST = bor(band(ST, 124), lshift(b2i(band(T, 0xff) == 0), 1), band(T, 128), b2i(T >= 0))
      elseif op == 0xa0 then
        Y = m[addr]
        ST = bor(band(ST, 125), lshift(b2i(Y == 0), 1), band(Y, 128))
      elseif op == 0x80 then
        m[addr] = Y
        self.store_address = addr
      end
    end
  end
  PC = band(PC + 1, 0xffff)
  self:store_state(PC, A, X, Y, ST, SP, addr, T)
  return 0
end

function Machine:store_state(PC, A, X, Y, ST, SP, addr, T)
  self.PC, self.A, self.X, self.Y, self.ST, self.SP, self.addr, self.T = PC, A, X, Y, ST, SP, addr, T
end

return SidCpu
