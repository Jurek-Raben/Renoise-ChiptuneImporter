-- A Z80 processor for the player code of AY chiptunes (see `AyRecorder`): a port of the Z80 of the WaveTableImporter
-- (src/shared/ay/z80.ts). It runs instruction by instruction; memory is a table of 64 KB (0-based, every byte set),
-- port accesses go through callbacks. It has the documented instruction set plus the undocumented parts players use:
-- the halves of IX and IY, SLL, and DDCB/FDCB results copied to a register. Flags follow "The Undocumented Z80
-- Documented" for S, Z, H, P/V, N and C; the undocumented bits 3 and 5 are only kept where they are simple (no player
-- branches on them).
--
-- Timing: an opcode fetch counts 4 cycles, a memory access 3 and a port access 4, without the internal cycles of an
-- instruction. The recorder only needs a budget per frame, which this undercounts a little (on the safe side).
--
-- Decoding follows the usual split of an opcode into its top two bits, the middle three and the bottom three
-- (see "Decoding Z80 opcodes" by Cristian Dinu). The registers are upvalues of one closure per processor (fastest in
-- LuaJIT); the TypeScript class keeps them as fields.

local bit = require('bit')

local Z80 = {}

local band, bor, bxor, bnot, lshift, rshift = bit.band, bit.bor, bit.bxor, bit.bnot, bit.lshift, bit.rshift

local FLAG_CARRY = 0x01
local FLAG_SUBTRACT = 0x02
local FLAG_PARITY = 0x04
local FLAG_HALF = 0x10
local FLAG_ZERO = 0x40
local FLAG_SIGN = 0x80
-- Bits 3 and 5.
local FLAG_UNDOCUMENTED = 0x28
local NOT_UNDOCUMENTED = 0xd7

local OPCODE_CYCLES = 4
local MEMORY_CYCLES = 3
local PORT_CYCLES = 4
local INTERRUPT_CYCLES = 13
-- IM 1 and the interrupt of IM 0 (with RST 38h on the data bus, as on the Spectrum and CPC).
local INTERRUPT_ADDRESS = 0x38

-- Register codes of the 8-bit operands: B C D E H L (HL) A.
local OPERAND_MEMORY = 6
local OPERAND_A = 7

-- Index modes: HL, or with a DD / FD prefix IX / IY.
local MODE_HL, MODE_IX, MODE_IY = 0, 1, 2

-- Sign, zero and the undocumented bits of every byte; the same with the parity flag (set for an even number of bits).
local SIGN_ZERO_FLAGS, SIGN_ZERO_PARITY_FLAGS = {}, {}
for value = 0, 255 do
  local flags = bor(band(value, bor(FLAG_SIGN, FLAG_UNDOCUMENTED)), value == 0 and FLAG_ZERO or 0)
  local bits, rest = 0, value
  while rest > 0 do
    bits = bits + band(rest, 1)
    rest = rshift(rest, 1)
  end
  SIGN_ZERO_FLAGS[value] = flags
  SIGN_ZERO_PARITY_FLAGS[value] = bor(flags, bits % 2 == 0 and FLAG_PARITY or 0)
end

-- Flags of the conditions NZ/Z, NC/C, PO/PE, P/M.
local CONDITION_FLAGS = { [0] = FLAG_ZERO, FLAG_CARRY, FLAG_PARITY, FLAG_SIGN }
-- Interrupt mode of ED 46/4E/66/6E (0), 56/76 (1), 5E/7E (2) by the low two bits of the middle field.
local INTERRUPT_MODES = { [0] = 0, 0, 1, 2 }

---@class Z80Registers
---@field a integer|nil
---@field f integer|nil
---@field b integer|nil
---@field c integer|nil
---@field d integer|nil
---@field e integer|nil
---@field h integer|nil
---@field l integer|nil
---@field alternate_af integer|nil
---@field alternate_bc integer|nil
---@field alternate_de integer|nil
---@field alternate_hl integer|nil
---@field ix integer|nil
---@field iy integer|nil
---@field sp integer|nil
---@field pc integer|nil
---@field i integer|nil

---@class Z80Processor
---@field run fun(cycle_limit: number) runs instructions until the cycle count reaches the limit or the processor halts
---@field interrupt fun(): boolean accepts a maskable interrupt when enabled
---@field cycles fun(): number cycles run so far
---@field set_cycles fun(value: number)
---@field halted fun(): boolean
---@field set_registers fun(registers: Z80Registers)

---A processor on a memory table and port callbacks.
---@param memory table<integer, integer> 0-based, all 65536 bytes set
---@param input fun(port: integer): integer
---@param output fun(port: integer, value: integer, cycles: number)
---@return Z80Processor
function Z80.new(memory, input, output)
  local a, f, b, c, d, e, h, l = 0xff, 0xff, 0, 0, 0, 0, 0, 0
  local alternate_af, alternate_bc, alternate_de, alternate_hl = 0, 0, 0, 0
  local ix, iy, sp, pc, i, r = 0, 0, 0xffff, 0, 0, 0
  local interrupts_enabled, interrupts_enabled_saved = false, false
  local interrupt_mode = 0
  local halted = false
  local cycles = 0
  local mode = MODE_HL

  local function fetch_opcode()
    local opcode = memory[pc]
    pc = band(pc + 1, 0xffff)
    r = bor(band(r, 0x80), band(r + 1, 0x7f))
    cycles = cycles + OPCODE_CYCLES
    return opcode
  end

  local function read(address)
    cycles = cycles + MEMORY_CYCLES
    return memory[band(address, 0xffff)]
  end

  local function write(address, value)
    cycles = cycles + MEMORY_CYCLES
    memory[band(address, 0xffff)] = band(value, 0xff)
  end

  local function fetch_byte()
    local value = read(pc)
    pc = band(pc + 1, 0xffff)
    return value
  end

  local function fetch_word()
    local low = fetch_byte()
    return bor(low, lshift(fetch_byte(), 8))
  end

  local function fetch_displacement()
    local value = fetch_byte()
    return value >= 0x80 and value - 0x100 or value
  end

  local function read_word(address)
    return bor(read(address), lshift(read(address + 1), 8))
  end

  local function write_word(address, value)
    write(address, band(value, 0xff))
    write(address + 1, rshift(band(value, 0xffff), 8))
  end

  local function port_in(port)
    cycles = cycles + PORT_CYCLES
    return band(input(band(port, 0xffff)), 0xff)
  end

  local function port_out(port, value)
    cycles = cycles + PORT_CYCLES
    output(band(port, 0xffff), band(value, 0xff), cycles)
  end

  local function push(value)
    sp = band(sp - 2, 0xffff)
    write_word(sp, value)
  end

  local function pop()
    local value = read_word(sp)
    sp = band(sp + 2, 0xffff)
    return value
  end

  local function get_bc()
    return bor(lshift(b, 8), c)
  end
  local function set_bc(value)
    b, c = band(rshift(value, 8), 0xff), band(value, 0xff)
  end
  local function get_de()
    return bor(lshift(d, 8), e)
  end
  local function set_de(value)
    d, e = band(rshift(value, 8), 0xff), band(value, 0xff)
  end
  local function get_hl()
    return bor(lshift(h, 8), l)
  end
  local function set_hl(value)
    h, l = band(rshift(value, 8), 0xff), band(value, 0xff)
  end
  local function get_af()
    return bor(lshift(a, 8), f)
  end
  local function set_af(value)
    a, f = band(rshift(value, 8), 0xff), band(value, 0xff)
  end

  -- HL, IX or IY by the prefix.
  local function get_index()
    if mode == MODE_IX then
      return ix
    elseif mode == MODE_IY then
      return iy
    end
    return get_hl()
  end
  local function set_index(value)
    value = band(value, 0xffff)
    if mode == MODE_IX then
      ix = value
    elseif mode == MODE_IY then
      iy = value
    else
      set_hl(value)
    end
  end

  -- Address of the (HL) operand: (HL), or (IX+d) / (IY+d) with the displacement fetched now.
  local function memory_operand_address()
    if mode == MODE_HL then
      return get_hl()
    end
    return band(get_index() + fetch_displacement(), 0xffff)
  end

  -- An 8-bit register; with a prefix, H and L are the halves of IX / IY unless `plain`.
  local function get_register(code, plain)
    if code == 0 then
      return b
    elseif code == 1 then
      return c
    elseif code == 2 then
      return d
    elseif code == 3 then
      return e
    elseif code == 4 then
      if plain or mode == MODE_HL then
        return h
      end
      return rshift(get_index(), 8)
    elseif code == 5 then
      if plain or mode == MODE_HL then
        return l
      end
      return band(get_index(), 0xff)
    elseif code == OPERAND_A then
      return a
    end
    error('(HL) is not a register')
  end

  local function set_register(code, value, plain)
    value = band(value, 0xff)
    if code == 0 then
      b = value
    elseif code == 1 then
      c = value
    elseif code == 2 then
      d = value
    elseif code == 3 then
      e = value
    elseif code == 4 then
      if plain or mode == MODE_HL then
        h = value
      else
        set_index(bor(band(get_index(), 0xff), lshift(value, 8)))
      end
    elseif code == 5 then
      if plain or mode == MODE_HL then
        l = value
      else
        set_index(bor(band(get_index(), 0xff00), value))
      end
    elseif code == OPERAND_A then
      a = value
    else
      error('(HL) is not a register')
    end
  end

  -- The 8-bit operand of an instruction that only reads it.
  local function read_operand(code)
    if code == OPERAND_MEMORY then
      return read(memory_operand_address())
    end
    return get_register(code)
  end

  -- BC, DE, HL (IX, IY), SP.
  local function get_pair(index)
    if index == 0 then
      return get_bc()
    elseif index == 1 then
      return get_de()
    elseif index == 2 then
      return get_index()
    end
    return sp
  end

  local function set_pair(index, value)
    value = band(value, 0xffff)
    if index == 0 then
      set_bc(value)
    elseif index == 1 then
      set_de(value)
    elseif index == 2 then
      set_index(value)
    else
      sp = value
    end
  end

  -- NZ, Z, NC, C, PO, PE, P, M.
  local function condition(code)
    local flag = CONDITION_FLAGS[rshift(code, 1)]
    if band(code, 1) == 1 then
      return band(f, flag) ~= 0
    end
    return band(f, flag) == 0
  end

  local function add(value, carry)
    local result = a + value + carry
    f = bor(
      SIGN_ZERO_FLAGS[band(result, 0xff)],
      band(rshift(result, 8), FLAG_CARRY),
      band(bxor(a, value, result), FLAG_HALF),
      rshift(band(band(bxor(a, bnot(value)), bxor(a, result)), 0x80), 5)
    )
    a = band(result, 0xff)
  end

  -- Subtraction; CP keeps A (`store` false).
  local function subtract(value, carry, store)
    local result = a - value - carry
    f = bor(
      band(SIGN_ZERO_FLAGS[band(result, 0xff)], NOT_UNDOCUMENTED),
      band(store and result or value, FLAG_UNDOCUMENTED),
      band(rshift(result, 8), FLAG_CARRY),
      FLAG_SUBTRACT,
      band(bxor(a, value, result), FLAG_HALF),
      rshift(band(band(bxor(a, value), bxor(a, result)), 0x80), 5)
    )
    if store then
      a = band(result, 0xff)
    end
  end

  -- ADD, ADC, SUB, SBC, AND, XOR, OR, CP.
  local function arithmetic(operation, value)
    local carry = band(f, FLAG_CARRY)
    if operation == 0 then
      add(value, 0)
    elseif operation == 1 then
      add(value, carry)
    elseif operation == 2 then
      subtract(value, 0, true)
    elseif operation == 3 then
      subtract(value, carry, true)
    elseif operation == 4 then
      a = band(a, value)
      f = bor(SIGN_ZERO_PARITY_FLAGS[a], FLAG_HALF)
    elseif operation == 5 then
      a = bxor(a, value)
      f = SIGN_ZERO_PARITY_FLAGS[a]
    elseif operation == 6 then
      a = bor(a, value)
      f = SIGN_ZERO_PARITY_FLAGS[a]
    else
      subtract(value, 0, false)
    end
  end

  local function increment(value)
    local result = band(value + 1, 0xff)
    f = bor(
      band(f, FLAG_CARRY),
      SIGN_ZERO_FLAGS[result],
      result == 0x80 and FLAG_PARITY or 0,
      band(result, 0x0f) == 0 and FLAG_HALF or 0
    )
    return result
  end

  local function decrement(value)
    local result = band(value - 1, 0xff)
    f = bor(
      band(f, FLAG_CARRY),
      FLAG_SUBTRACT,
      SIGN_ZERO_FLAGS[result],
      value == 0x80 and FLAG_PARITY or 0,
      band(value, 0x0f) == 0 and FLAG_HALF or 0
    )
    return result
  end

  local function add16(first, second)
    local result = first + second
    f = bor(
      band(f, bor(FLAG_SIGN, FLAG_ZERO, FLAG_PARITY)),
      band(rshift(result, 16), FLAG_CARRY),
      band(rshift(bxor(first, second, result), 8), FLAG_HALF),
      band(rshift(result, 8), FLAG_UNDOCUMENTED)
    )
    return band(result, 0xffff)
  end

  local function add_with_carry16(value)
    local hl = get_hl()
    local result = hl + value + band(f, FLAG_CARRY)
    f = bor(
      band(rshift(result, 16), FLAG_CARRY),
      band(rshift(bxor(hl, value, result), 8), FLAG_HALF),
      band(result, 0xffff) == 0 and FLAG_ZERO or 0,
      band(rshift(result, 8), bor(FLAG_SIGN, FLAG_UNDOCUMENTED)),
      rshift(band(band(bxor(hl, bnot(value)), bxor(hl, result)), 0x8000), 13)
    )
    set_hl(band(result, 0xffff))
  end

  local function subtract_with_carry16(value)
    local hl = get_hl()
    local result = hl - value - band(f, FLAG_CARRY)
    f = bor(
      FLAG_SUBTRACT,
      band(rshift(result, 16), FLAG_CARRY),
      band(rshift(bxor(hl, value, result), 8), FLAG_HALF),
      band(result, 0xffff) == 0 and FLAG_ZERO or 0,
      band(rshift(result, 8), bor(FLAG_SIGN, FLAG_UNDOCUMENTED)),
      rshift(band(band(bxor(hl, value), bxor(hl, result)), 0x8000), 13)
    )
    set_hl(band(result, 0xffff))
  end

  -- RLC, RRC, RL, RR, SLA, SRA, SLL, SRL.
  local function rotate(operation, value)
    local result, carry
    if operation == 0 then
      carry = rshift(value, 7)
      result = bor(lshift(value, 1), carry)
    elseif operation == 1 then
      carry = band(value, 1)
      result = bor(rshift(value, 1), lshift(carry, 7))
    elseif operation == 2 then
      carry = rshift(value, 7)
      result = bor(lshift(value, 1), band(f, FLAG_CARRY))
    elseif operation == 3 then
      carry = band(value, 1)
      result = bor(rshift(value, 1), lshift(band(f, FLAG_CARRY), 7))
    elseif operation == 4 then
      carry = rshift(value, 7)
      result = lshift(value, 1)
    elseif operation == 5 then
      carry = band(value, 1)
      result = bor(rshift(value, 1), band(value, 0x80))
    elseif operation == 6 then
      carry = rshift(value, 7)
      result = bor(lshift(value, 1), 1)
    else
      carry = band(value, 1)
      result = rshift(value, 1)
    end
    result = band(result, 0xff)
    f = bor(SIGN_ZERO_PARITY_FLAGS[result], carry)
    return result
  end

  local function test_bit(number, value, undocumented_source)
    local result = band(value, lshift(1, number))
    f = bor(
      band(f, FLAG_CARRY),
      FLAG_HALF,
      result == 0 and bor(FLAG_ZERO, FLAG_PARITY) or 0,
      band(result, FLAG_SIGN),
      band(undocumented_source, FLAG_UNDOCUMENTED)
    )
  end

  -- RES / SET / rotation result of a CB operation.
  local function bit_result(operation, number, value)
    if operation == 0 then
      return rotate(number, value)
    elseif operation == 2 then
      return band(value, bnot(lshift(1, number)))
    end
    return bor(value, lshift(1, number))
  end

  -- CB prefix: rotations, BIT, RES, SET.
  local function execute_bits(opcode)
    local operation = rshift(opcode, 6)
    local number = band(rshift(opcode, 3), 7)
    local code = band(opcode, 7)
    local value
    if code == OPERAND_MEMORY then
      value = read(get_hl())
    else
      value = get_register(code)
    end
    if operation == 1 then
      test_bit(number, value, value)
      return
    end
    local result = bit_result(operation, number, value)
    if code == OPERAND_MEMORY then
      write(get_hl(), result)
    else
      set_register(code, result)
    end
  end

  -- DD CB d op / FD CB d op: the operation on (IX+d), its result also copied to a register (undocumented).
  local function execute_indexed_bits()
    local address = band(get_index() + fetch_displacement(), 0xffff)
    local opcode = fetch_byte()
    local operation = rshift(opcode, 6)
    local number = band(rshift(opcode, 3), 7)
    local code = band(opcode, 7)
    local value = read(address)
    if operation == 1 then
      test_bit(number, value, rshift(address, 8))
      return
    end
    local result = bit_result(operation, number, value)
    write(address, result)
    if code ~= OPERAND_MEMORY then
      set_register(code, result, true)
    end
  end

  -- RLCA, RRCA, RLA, RRA, DAA, CPL, SCF, CCF.
  local function execute_accumulator_operation(operation)
    local kept = band(f, bor(FLAG_SIGN, FLAG_ZERO, FLAG_PARITY))
    if operation == 0 then
      local carry = rshift(a, 7)
      a = band(bor(lshift(a, 1), carry), 0xff)
      f = bor(kept, band(a, FLAG_UNDOCUMENTED), carry)
    elseif operation == 1 then
      local carry = band(a, 1)
      a = band(bor(rshift(a, 1), lshift(carry, 7)), 0xff)
      f = bor(kept, band(a, FLAG_UNDOCUMENTED), carry)
    elseif operation == 2 then
      local carry = rshift(a, 7)
      a = band(bor(lshift(a, 1), band(f, FLAG_CARRY)), 0xff)
      f = bor(kept, band(a, FLAG_UNDOCUMENTED), carry)
    elseif operation == 3 then
      local carry = band(a, 1)
      a = band(bor(rshift(a, 1), lshift(band(f, FLAG_CARRY), 7)), 0xff)
      f = bor(kept, band(a, FLAG_UNDOCUMENTED), carry)
    elseif operation == 4 then
      local correction = 0
      local carry = band(f, FLAG_CARRY)
      if band(f, FLAG_HALF) ~= 0 or band(a, 0x0f) > 9 then
        correction = 0x06
      end
      if carry ~= 0 or a > 0x99 then
        correction = bor(correction, 0x60)
        carry = FLAG_CARRY
      end
      local subtracting = band(f, FLAG_SUBTRACT)
      local half
      if subtracting ~= 0 then
        half = (band(f, FLAG_HALF) ~= 0 and band(a, 0x0f) < 6) and FLAG_HALF or 0
      else
        half = band(a, 0x0f) > 9 and FLAG_HALF or 0
      end
      if subtracting ~= 0 then
        a = band(a - correction, 0xff)
      else
        a = band(a + correction, 0xff)
      end
      f = bor(SIGN_ZERO_PARITY_FLAGS[a], carry, half, subtracting)
    elseif operation == 5 then
      a = bxor(a, 0xff)
      f = bor(band(f, NOT_UNDOCUMENTED), FLAG_HALF, FLAG_SUBTRACT, band(a, FLAG_UNDOCUMENTED))
    elseif operation == 6 then
      f = bor(kept, FLAG_CARRY, band(a, FLAG_UNDOCUMENTED))
    else
      f = bor(kept, band(f, FLAG_CARRY) ~= 0 and FLAG_HALF or FLAG_CARRY, band(a, FLAG_UNDOCUMENTED))
    end
  end

  -- LD I,A, LD R,A, LD A,I, LD A,R, RRD, RLD.
  local function execute_special_register(operation)
    if operation == 0 then
      i = a
    elseif operation == 1 then
      r = a
    elseif operation == 2 or operation == 3 then
      a = operation == 2 and i or r
      f = bor(band(f, FLAG_CARRY), SIGN_ZERO_FLAGS[a], interrupts_enabled_saved and FLAG_PARITY or 0)
    elseif operation == 4 then
      local hl = get_hl()
      local value = read(hl)
      write(hl, bor(lshift(a, 4), rshift(value, 4)))
      a = bor(band(a, 0xf0), band(value, 0x0f))
      f = bor(band(f, FLAG_CARRY), SIGN_ZERO_PARITY_FLAGS[a])
    elseif operation == 5 then
      local hl = get_hl()
      local value = read(hl)
      write(hl, bor(lshift(value, 4), band(a, 0x0f)))
      a = bor(band(a, 0xf0), rshift(value, 4))
      f = bor(band(f, FLAG_CARRY), SIGN_ZERO_PARITY_FLAGS[a])
    end
  end

  -- LDI, CPI, INI, OUTI and their decrementing and repeating forms.
  local function execute_block_transfer(middle, kind)
    local step = band(middle, 1) == 0 and 1 or -1
    local repeating = middle >= 6
    if kind == 0 then
      local value = read(get_hl())
      write(get_de(), value)
      set_hl(band(get_hl() + step, 0xffff))
      set_de(band(get_de() + step, 0xffff))
      set_bc(band(get_bc() - 1, 0xffff))
      local bc = get_bc()
      f = bor(band(f, bor(FLAG_SIGN, FLAG_ZERO, FLAG_CARRY)), bc ~= 0 and FLAG_PARITY or 0)
      if repeating and bc ~= 0 then
        pc = band(pc - 2, 0xffff)
      end
    elseif kind == 1 then
      local value = read(get_hl())
      local result = band(a - value, 0xff)
      set_hl(band(get_hl() + step, 0xffff))
      set_bc(band(get_bc() - 1, 0xffff))
      local bc = get_bc()
      f = bor(
        band(f, FLAG_CARRY),
        FLAG_SUBTRACT,
        band(SIGN_ZERO_FLAGS[result], NOT_UNDOCUMENTED),
        band(bxor(a, value, result), FLAG_HALF),
        bc ~= 0 and FLAG_PARITY or 0
      )
      if repeating and bc ~= 0 and result ~= 0 then
        pc = band(pc - 2, 0xffff)
      end
    elseif kind == 2 then
      local value = port_in(get_bc())
      write(get_hl(), value)
      set_hl(band(get_hl() + step, 0xffff))
      b = band(b - 1, 0xff)
      f = bor(SIGN_ZERO_FLAGS[b], FLAG_SUBTRACT)
      if repeating and b ~= 0 then
        pc = band(pc - 2, 0xffff)
      end
    else
      local value = read(get_hl())
      b = band(b - 1, 0xff)
      port_out(get_bc(), value)
      set_hl(band(get_hl() + step, 0xffff))
      f = bor(SIGN_ZERO_FLAGS[b], FLAG_SUBTRACT)
      if repeating and b ~= 0 then
        pc = band(pc - 2, 0xffff)
      end
    end
  end

  -- ED prefix (an index prefix before it has no effect).
  local function execute_extended(opcode)
    mode = MODE_HL
    local top = rshift(opcode, 6)
    local middle = band(rshift(opcode, 3), 7)
    local bottom = band(opcode, 7)
    local pair = rshift(middle, 1)
    local odd = band(middle, 1) == 1
    if top == 2 and bottom <= 3 and middle >= 4 then
      execute_block_transfer(middle, bottom)
      return
    end
    if top ~= 1 then
      return
    end
    if bottom == 0 then
      local value = port_in(get_bc())
      f = bor(band(f, FLAG_CARRY), SIGN_ZERO_PARITY_FLAGS[value])
      if middle ~= OPERAND_MEMORY then
        set_register(middle, value)
      end
    elseif bottom == 1 then
      port_out(get_bc(), middle == OPERAND_MEMORY and 0 or get_register(middle))
    elseif bottom == 2 then
      if odd then
        add_with_carry16(get_pair(pair))
      else
        subtract_with_carry16(get_pair(pair))
      end
    elseif bottom == 3 then
      local address = fetch_word()
      if odd then
        set_pair(pair, read_word(address))
      else
        write_word(address, get_pair(pair))
      end
    elseif bottom == 4 then
      local value = a
      a = 0
      subtract(value, 0, true)
    elseif bottom == 5 then
      interrupts_enabled = interrupts_enabled_saved
      pc = pop()
    elseif bottom == 6 then
      interrupt_mode = INTERRUPT_MODES[band(middle, 3)]
    else
      execute_special_register(middle)
    end
  end

  local execute

  -- JP nn, CB, OUT (n),A, IN A,(n), EX (SP),HL, EX DE,HL, DI, EI.
  local function execute_miscellaneous(operation)
    if operation == 0 then
      pc = fetch_word()
    elseif operation == 1 then
      execute_bits(fetch_opcode())
    elseif operation == 2 then
      port_out(bor(lshift(a, 8), fetch_byte()), a)
    elseif operation == 3 then
      a = port_in(bor(lshift(a, 8), fetch_byte()))
    elseif operation == 4 then
      local value = read_word(sp)
      write_word(sp, get_index())
      set_index(value)
    elseif operation == 5 then
      local de = get_de()
      set_de(get_hl())
      set_hl(de)
    elseif operation == 6 then
      interrupts_enabled, interrupts_enabled_saved = false, false
    else
      interrupts_enabled, interrupts_enabled_saved = true, true
    end
  end

  local function execute_block_zero(middle, bottom, pair, odd)
    if bottom == 0 then
      if middle == 0 then
        return
      end
      if middle == 1 then
        local af = get_af()
        set_af(alternate_af)
        alternate_af = af
        return
      end
      local displacement = fetch_displacement()
      local jump
      if middle == 2 then
        b = band(b - 1, 0xff)
        jump = b ~= 0
      else
        jump = middle == 3 or condition(middle - 4)
      end
      if jump then
        pc = band(pc + displacement, 0xffff)
      end
    elseif bottom == 1 then
      if odd then
        set_index(add16(get_index(), get_pair(pair)))
      else
        set_pair(pair, fetch_word())
      end
    elseif bottom == 2 then
      if pair == 2 then
        local address = fetch_word()
        if odd then
          set_index(read_word(address))
        else
          write_word(address, get_index())
        end
        return
      end
      local address
      if pair == 0 then
        address = get_bc()
      elseif pair == 1 then
        address = get_de()
      else
        address = fetch_word()
      end
      if odd then
        a = read(address)
      else
        write(address, a)
      end
    elseif bottom == 3 then
      set_pair(pair, get_pair(pair) + (odd and -1 or 1))
    elseif bottom <= 6 then
      if middle == OPERAND_MEMORY then
        local address = memory_operand_address()
        if bottom == 6 then
          write(address, fetch_byte())
        elseif bottom == 4 then
          write(address, increment(read(address)))
        else
          write(address, decrement(read(address)))
        end
        return
      end
      if bottom == 6 then
        set_register(middle, fetch_byte())
      elseif bottom == 4 then
        set_register(middle, increment(get_register(middle)))
      else
        set_register(middle, decrement(get_register(middle)))
      end
    else
      execute_accumulator_operation(middle)
    end
  end

  local function execute_block_three(middle, bottom, pair, odd)
    if bottom == 0 then
      if condition(middle) then
        pc = pop()
      end
    elseif bottom == 1 then
      if not odd then
        local value = pop()
        if pair == 3 then
          set_af(value)
        else
          set_pair(pair, value)
        end
        return
      end
      if pair == 0 then
        pc = pop()
      elseif pair == 1 then
        local bc, de, hl = get_bc(), get_de(), get_hl()
        set_bc(alternate_bc)
        set_de(alternate_de)
        set_hl(alternate_hl)
        alternate_bc, alternate_de, alternate_hl = bc, de, hl
      elseif pair == 2 then
        pc = get_index()
      else
        sp = get_index()
      end
    elseif bottom == 2 then
      local address = fetch_word()
      if condition(middle) then
        pc = address
      end
    elseif bottom == 3 then
      execute_miscellaneous(middle)
    elseif bottom == 4 then
      local address = fetch_word()
      if condition(middle) then
        push(pc)
        pc = address
      end
    elseif bottom == 5 then
      if not odd then
        push(pair == 3 and get_af() or get_pair(pair))
        return
      end
      if pair == 0 then
        local address = fetch_word()
        push(pc)
        pc = address
      elseif pair == 2 then
        execute_extended(fetch_opcode())
      else
        -- DD / FD: the next opcode uses IX / IY (a second prefix replaces the first).
        mode = pair == 1 and MODE_IX or MODE_IY
        local next_opcode = fetch_opcode()
        if next_opcode == 0xcb then
          execute_indexed_bits()
        else
          execute(next_opcode)
        end
      end
    elseif bottom == 6 then
      arithmetic(middle, fetch_byte())
    else
      push(pc)
      pc = middle * 8
    end
  end

  execute = function(opcode)
    local top = rshift(opcode, 6)
    local middle = band(rshift(opcode, 3), 7)
    local bottom = band(opcode, 7)

    if top == 1 then
      if middle == OPERAND_MEMORY and bottom == OPERAND_MEMORY then
        halted = true
      elseif middle == OPERAND_MEMORY then
        write(memory_operand_address(), get_register(bottom, true))
      elseif bottom == OPERAND_MEMORY then
        set_register(middle, read(memory_operand_address()), true)
      else
        set_register(middle, get_register(bottom))
      end
      return
    end
    if top == 2 then
      arithmetic(middle, read_operand(bottom))
      return
    end
    local pair = rshift(middle, 1)
    local odd = band(middle, 1) == 1
    if top == 0 then
      execute_block_zero(middle, bottom, pair, odd)
    else
      execute_block_three(middle, bottom, pair, odd)
    end
  end

  local processor = {}

  function processor.run(cycle_limit)
    while cycles < cycle_limit and not halted do
      mode = MODE_HL
      execute(fetch_opcode())
    end
  end

  function processor.interrupt()
    if not interrupts_enabled then
      return false
    end
    halted = false
    interrupts_enabled, interrupts_enabled_saved = false, false
    r = bor(band(r, 0x80), band(r + 1, 0x7f))
    push(pc)
    if interrupt_mode == 2 then
      pc = read_word(bor(lshift(i, 8), 0xff))
    else
      pc = INTERRUPT_ADDRESS
    end
    cycles = cycles + INTERRUPT_CYCLES
    return true
  end

  function processor.cycles()
    return cycles
  end

  function processor.set_cycles(value)
    cycles = value
  end

  function processor.halted()
    return halted
  end

  function processor.set_registers(registers)
    a = registers.a or a
    f = registers.f or f
    b = registers.b or b
    c = registers.c or c
    d = registers.d or d
    e = registers.e or e
    h = registers.h or h
    l = registers.l or l
    alternate_af = registers.alternate_af or alternate_af
    alternate_bc = registers.alternate_bc or alternate_bc
    alternate_de = registers.alternate_de or alternate_de
    alternate_hl = registers.alternate_hl or alternate_hl
    ix = registers.ix or ix
    iy = registers.iy or iy
    sp = registers.sp or sp
    pc = registers.pc or pc
    i = registers.i or i
  end

  return processor
end

return Z80
