#!/usr/bin/lua

local ByteStack = require("bytestack")
local CellStack = require("cellstack")
local Input = require("input")
local Dataspace = require("dataspace")
local Dictionary = require("dictionary")

local dataStack = CellStack:new()
local returnStack = ByteStack:new()

local includeDirs = {}
local verboseMode = false
local nonFlags = {}

while #arg > 0 do
  local argument = table.remove(arg, 1)
  if argument == "-v" then
    verboseMode = true
  elseif argument == "-i" then
    assert(#arg > 0, "Ran out of args when processing -i argument!")
    table.insert(includeDirs, table.remove(arg, 1))
  elseif argument == "-" then
    -- "-" is parsed as reading from stdin
    table.insert(nonFlags, argument)
  else
    assert(string.sub(argument,1,1) ~= "-", "Unrecognized flag: " .. argument)
    table.insert(nonFlags, argument)
  end
end
arg = nonFlags

assert(#arg == 2, "Two arguments are required: ./snes-forth.lua [input] [output]")

local input = Input:new{
  includeDirs = includeDirs,
}
if arg[1] == "-" then
  input:fromStdin()
else
  input:include(arg[1])
end

local outputs = io.stdout
local infos = io.stdout
local errors = io.stderr
local dumpFileName = "dataspace.dump"
local dumpFile = assert(io.open(dumpFileName, "w"))

local NUM_BANKS = 4

local dataspace = Dataspace:new(NUM_BANKS)
local dictionaries = {}
for bank=0,NUM_BANKS-1 do
  dictionaries[bank] = Dictionary:new()
end

local running = true
local ip = 0

local function assertAddr(cond, message, addr)
  dataspace:assertAddr(dumpFile, cond, message, addr)
end

local function toSigned(unsignedWord)
  if unsignedWord > 0x7FFF then
    return unsignedWord - 0x10000
  end
  return unsignedWord
end

local function toUnsigned(signedWord)
  return signedWord & 0xFFFF
end

-- Truncate the given value to the lower 16 bits.
local function truncWord(v)
  return v & 0xFFFF
end

-- Clear non-bank bits of an address.
local function bankBits(addr)
  return addr & 0xFF0000
end

-- Clear the non-local bits of an address.
local function localBits(addr)
  return addr & 0xFFFF
end

local function getCodeDictionary()
  local bank = dataspace:getCodeBank()
  assert(bank >= 0 and bank < NUM_BANKS)
  return dictionaries[bank]
end

local function dictionaryForAddr(longAddr)
  local bank = Dataspace.bankByte(longAddr)
  return dictionaries[bank]
end

local Jump = Dataspace.Native:new()

function Jump:size()
  return 3
end

-- Closes over returnStack and ip
function Jump:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local jumpAddr = self:addr(dataspace, opAddr)
  ip = bankBits(ip) | jumpAddr
end

function Jump:addr(dataspace, opAddr)
  return dataspace:getWord(opAddr + 1)
end

-- Closes over dictionary
function Jump:toString(dataspace, opAddr)
  local jumpAddr = self:addr(dataspace, opAddr)
  local localDictionary = assert(dictionaryForAddr(opAddr))
  local name = localDictionary:addrName(jumpAddr)
  if not name then
    return string.format("Jump to $%04X (missing name)", jumpAddr)
  end
  return string.format("Jump $%04X (to %s)", jumpAddr, name)
end

-- Closes over dictionary
function Jump:asm(dataspace, opAddr)
  local jumpAddr = self:addr(dataspace, opAddr)
  local bank = Dataspace.bankByte(opAddr)
  local longAddr = bank << 16 | jumpAddr

  -- Prefer to use a label if we have one.
  local label = dataspace:getLabelAtAddr(longAddr)
  if label then
    return string.format([[
      jmp %s
    ]], Dataspace.bankLabel(bank, label))
  else
    -- TODO: Assert that we're in sized space. Or maybe just assert that we
    -- can get an address/label for the given (Lua) address?
    return string.format([[
      jmp $%04X ; Cross our fingers!
    ]], jumpAddr)
  end
end

local function compileJump(addr)
  dataspace:compile(Jump:new())
  dataspace:compileWord(addr)
end

local Rts = Dataspace.Native:new()

Rts.type = "rts"

function Rts:size()
  return 1
end

-- Should be called at the end of every (normal) native words runtime() to
-- return control to the caller.
local function rts()
  -- The +1 immitates 65c02 behavior, where the value pushed on the stack is one
  -- prior to the address we wish to resume at.
  ip = bankBits(ip) | localBits(returnStack:popWord() + 1)
end

-- Closes over dataStack and ip
function Rts:runtime(dataspace, opAddr)
  rts()
end

function Rts:toString(dataspace, opAddr)
  return "Rts"
end

function Rts:asm(dataspace, opAddr)
  return [[
    rts
  ]]
end

local function compileRts()
  -- This performs tail-call optimization (TCO) if the previous instruction
  -- supports it.
  local previousInstAddr = dataspace:getCodeHere() - 3
  local previousInst = dataspace[previousInstAddr]
  if previousInst and previousInst.type == "call" then
    local xt = previousInst:addr(dataspace, previousInstAddr)
    local dictEntry = getCodeDictionary():findXt(xt)
    if dictEntry and dictEntry.tcoEnabled then
      dataspace[dataspace:getCodeHere() - 3] = Jump:new()
    end
  end
  -- The Rts is compiled either way in case it's a branch target.
  dataspace:compile(Rts:new())
end

local Rtl = Dataspace.Native:new()

Rtl.type = "rtl"

function Rtl:size()
  return 1
end

-- Should be called at the end of every (normal) native words runtime() to
-- return control to the caller.
local function rtl()
  -- The +1 immitates 65c02 behavior, where the value pushed on the stack is one
  -- prior to the address we wish to resume at.
  ip = returnStack:popAddress() + 1
end

-- Closes over dataStack and ip
function Rtl:runtime(dataspace, opAddr)
  rtl()
end

function Rtl:toString(dataspace, opAddr)
  return "Rtl"
end

function Rtl:asm(dataspace, opAddr)
  return [[
    rtl
  ]]
end

local function compileRtl()
  -- TODO: We could theoretically also support TCO here, but it's more annoying
  -- so not a priority.
  dataspace:compile(Rtl:new())
end

local Call = Dataspace.Native:new()

Call.type = "call"

function Call:size()
  return 3
end

-- Closes over returnStack and ip
function Call:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local localAddr = self:addr(dataspace, opAddr)
  -- This mimics the 65c02 behavior of pushing one byte prior to the actual
  -- return address.
  returnStack:pushWord(localBits(ip - 1))
  ip = bankBits(ip) | localAddr
end

function Call:addr(dataspace, opAddr)
  return dataspace:getWord(opAddr + 1)
end

-- Closes over dictionary
function Call:toString(dataspace, opAddr)
  local callAddr = self:addr(dataspace, opAddr)
  local localDictionary = assert(dictionaryForAddr(opAddr))
  local name = localDictionary:addrName(callAddr)
  if not name then
    return string.format("Call to $%04X (missing name)", callAddr)
  end
  return string.format("Call $%04X (to %s)", callAddr, name)
end

-- Closes over dictionary
function Call:asm(dataspace, opAddr)
  local callAddr = self:addr(dataspace, opAddr)
  local bank = Dataspace.bankByte(opAddr)
  local longAddr = bank << 16 | callAddr

  -- TODO: This logic should be shared between Call and Jump (LongCall?).
  local label = dataspace:getLabelAtAddr(longAddr)
  if label then
    return string.format([[
      jsr %s
    ]], Dataspace.bankLabel(bank, label))
  else
    -- TODO: Assert that we're in sized space. Or maybe just assert that we
    -- can get an address/label for the given (Lua) address?
    return string.format([[
      jsr $%04X ; Cross our fingers!
    ]], callAddr)
  end
end

local function compileCall(addr)
  dataspace:compile(Call:new())
  dataspace:compileWord(addr)
end

-- Set up trampolines in each bank so we can make long calls.
local function compileTrampoline()
  local addr = dataspace:getCodeHere()
  compileRtl()
  return addr
end

local function setupTrampolines()
  local bankTrampolines = {}
  local originalBank = dataspace:getCodeBank()
  for bank=0,NUM_BANKS-1 do
    dataspace:setCodeBank(bank)
    bankTrampolines[bank] = compileTrampoline()
  end
  dataspace:setCodeBank(originalBank)
  return bankTrampolines
end

local bankTrampolineAddrs = setupTrampolines()

local LongCall = Dataspace.Native:new()

LongCall.type = "longcall"

function LongCall:size()
  return 11
end

-- Closes over returnStack and ip
function LongCall:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local nextAddr = self:nextAddr(dataspace, opAddr)
  local targetTrampoline = self:targetTrampoline(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)
  returnStack:pushAddress(nextAddr)
  returnStack:pushWord(targetTrampoline)
  ip = addr
end

function LongCall:nextAddr(dataspace, opAddr)
  return dataspace:getAddr(opAddr + 2)
end

function LongCall:targetTrampoline(dataspace, opAddr)
  return dataspace:getAddr(opAddr + 5)
end

function LongCall:addr(dataspace, opAddr)
  return dataspace:getAddr(opAddr + 8)
end

-- Closes over dictionary
function LongCall:toString(dataspace, opAddr)
  local nextAddr = self:nextAddr(dataspace, opAddr)
  local targetTrampoline = self:targetTrampoline(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)
  -- TODO: Pretty printing the word name instead of the label.
  local label = dataspace:getLabelAtAddr(addr)
  if label then
    return string.format("LongCall %s via $%04X returning to $%04X", Dataspace.bankLabel(Dataspace.bankByte(addr), label), targetTrampoline, nextAddr)
  end
  return string.format("LongCall $%06X via $%04X returning to $%04X", addr, targetTrampoline, nextAddr)
end

-- Closes over dictionary
function LongCall:asm(dataspace, opAddr)
  local nextAddr = self:nextAddr(dataspace, opAddr)
  local targetTrampoline = self:targetTrampoline(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)

  local label = dataspace:getLabelAtAddr(addr)
  if label then
    return string.format([[
    :
      phk       ; 1 this bank
      pea $%04X ; 3 next instruction
      pea $%04X ; 3 trampoline of the target bank
      jml %s    ; 4
    .assert * - (:-) = 11, error, "Unexpected size"
    ]], nextAddr, targetTrampoline, Dataspace.bankLabel(Dataspace.bankByte(addr), label))
  else
    return string.format([[
    :
      phk       ; 1 this bank
      pea $%04X ; 3 next instruction
      pea $%04X ; 3 trampoline of the target bank
      jml $%04X ; 4
    .assert * - (:-) = 11, error, "Unexpected size"
    ]], nextAddr, targetTrampoline, addr)
  end
end

local function compileLongCall(addr)
  local bank = Dataspace.bankByte(addr)
  -- This address and nextAddr follow the 65c02 behavior of pushing one byte
  -- prior to the intended return address.
  local targetTrampoline = assert(bankTrampolineAddrs[bank]) - 1

  local longCallEntry = LongCall:new()
  local nextAddr = dataspace:getCodeHere() + longCallEntry:size() - 1

  dataspace:compile(longCallEntry)
  dataspace:allotCodeBytes(1)
  dataspace:compileWord(localBits(nextAddr))
  dataspace:allotCodeBytes(1)
  dataspace:compileWord(localBits(targetTrampoline))
  dataspace:allotCodeBytes(1)
  dataspace:compileAddress(addr)
end

local Branch0 = Dataspace.Native:new()

function Branch0:size()
  return 10
end

-- Closes over ip
function Branch0:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local offset = self:offset(dataspace, opAddr)
  if dataStack:pop() == 0 then
    ip = dataspace:fromRelativeAddress(ip, offset)
  end
end

function Branch0:offset(dataspace, opAddr)
  return toSigned(dataspace:getWord(opAddr + 8))
end

function Branch0:toString(dataspace, opAddr)
  local offset = self:offset(dataspace, opAddr)
  local addr = opAddr + offset + self:size()
  return string.format("Branch0 $%04X (to $%04X)", offset, addr)
end

function Branch0:asm(dataspace, opAddr)
  local branchOffset = self:offset(dataspace, opAddr)
  return string.format([[
    lda z:1, X     ; 2 bytes
    inx            ; 1 byte
    inx            ; 1 byte
    tay            ; 1 byte
    bne :+         ; 2 bytes
    brl (:+)+%d    ; 1 byte prior to branch offset ($%04X)
  :
  ]], branchOffset, toUnsigned(branchOffset))
end

local function compileBranch0(offset)
  local branchEntry = Branch0:new()
  dataspace:compile(branchEntry)
  -- A couple of filler words so addresses stay correct. Other than this space
  -- we compile 3 bytes of code (the op above and the offset below).
  dataspace:allotCodeBytes(branchEntry:size() - 2 - 1)
  local offsetAddr = dataspace:getCodeHere()
  dataspace:compileWord(offset)
  return offsetAddr
end

local function compileBranch0To(addr)
  local offsetAddr = compileBranch0(0x9999)
  dataspace:setWord(
    offsetAddr,
    toUnsigned(dataspace:getRelativeAddr(dataspace:getCodeHere(), addr)))
end

-- Creates a branch with a placeholder. Returns a closure that can be called to
-- update the placeholder to the current code HERE.
local function compileForwardBranch0()
  local branchOffsetAddr = compileBranch0(0x9999)
  return {
    toHere = function()
      local branchOffset = toUnsigned(
        dataspace:getRelativeAddr(branchOffsetAddr + 2, dataspace:getCodeHere()))
      dataspace:setWord(branchOffsetAddr, branchOffset)
    end
  }
end

local Branch = Dataspace.Native:new()

function Branch:size()
  return 3
end

-- Closes over ip
function Branch:runtime(dataspace, opAddr)
  -- Branch location is an offset from the beginning of the next instruction.
  ip = ip + self:size()
  local offset = self:offset(dataspace, opAddr)
  ip = dataspace:fromRelativeAddress(ip, offset)
end

function Branch:offset(dataspace, opAddr)
  return toSigned(dataspace:getWord(opAddr + 1))
end

function Branch:toString(dataspace, opAddr)
  local offset = self:offset(dataspace, opAddr)
  local addr = opAddr + offset + self:size()
  return string.format("Branch $%04X (to $%04X)", offset, addr)
end

function Branch:asm(dataspace, opAddr)
  local branchOffset = self:offset(dataspace, opAddr)
  return string.format([[
    brl (:+)+%d    ; branch offset = $%04X
  :
  ]], branchOffset, toUnsigned(branchOffset))
end

local function compileBranch(offset)
  dataspace:compile(Branch:new())
  local offsetAddr = dataspace:getCodeHere()
  dataspace:compileWord(offset)
  return offsetAddr
end

local function compileBranchTo(addr)
  local offsetAddr = compileBranch(0x9999)
  -- TODO: This needs to be an address in the same bank.
  dataspace:setWord(
    offsetAddr,
    toUnsigned(dataspace:getRelativeAddr(dataspace:getCodeHere(), addr)))
end

local function compileForwardBranch()
  local branchOffsetAddr = compileBranch(0x9999)
  return {
    toHere = function()
      local branchOffset = toUnsigned(
        dataspace:getRelativeAddr(branchOffsetAddr + 2, dataspace:getCodeHere()))
      dataspace:setWord(branchOffsetAddr, branchOffset)
    end
  }
end

local Lit = Dataspace.Native:new()

Lit.type = "lit"

function Lit:size()
  -- See :asm(), below.
  return 3 + 1 + 1 + 2
end

-- Closes over dataStack and ip
function Lit:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local value = self:value(dataspace, opAddr)
  dataStack:push(value)
end

function Lit:value(dataspace, opAddr)
  return dataspace:getWord(opAddr + 1)
end

function Lit:toString(dataspace, opAddr)
  local value = self:value(dataspace, opAddr)
  return string.format("Lit $%04X", value)
end

function Lit:asm(dataspace, opAddr)
  local value = self:value(dataspace, opAddr)
  return string.format([[
    lda #$%04X ; dataspace address, 3 bytes
    dex        ; 1 byte
    dex        ; 1 byte
    sta z:1, X ; 2 bytes
  ]], value)
end

local function compileLit(value)
  dataspace:compile(Lit:new())
  dataspace:compileWord(value)
  -- Garbage bytes to fill for assembly.
  dataspace:allotCodeBytes(1 + 1 + 2)
  -- TODO: assert that we've added bytes equal to Lit:size()
end

-- Right now this is the same as `['] name ,`.
local function compileXtLit(name)
  return compileLit(getCodeDictionary():findAddr(name))
end

local Fetch = Dataspace.Native:new()

Fetch.type = "fetch"

function Fetch:size()
  -- See :asm(), below.
  return 3 + 1 + 1 + 2
end

-- Closes over dataStack and ip
function Fetch:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local localAddr = self:addr(dataspace, opAddr)
  dataStack:push(dataspace:getLocalWord(localAddr))
end

function Fetch:addr(dataspace, opAddr)
  return dataspace:getWord(opAddr + 1)
end

function Fetch:toString(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)
  return string.format("Fetch $%04X", addr)
end

function Fetch:asm(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)
  return string.format([[
    lda $%04X  ; dataspace address, 3 bytes
    dex        ; 1 byte
    dex        ; 1 byte
    sta z:1, X ; 2 bytes
  ]], addr)
end

local Store = Dataspace.Native:new()

Store.type = "store"

function Store:size()
  -- See :asm(), below.
  return 3 + 1 + 1 + 2
end

-- Closes over dataStack and ip
function Store:runtime(dataspace, opAddr)
  ip = ip + self:size()
  local addr = self:addr(dataspace, opAddr)
  local val = dataStack:pop()
  dataspace:setLocalWord(addr, val)
end

function Store:addr(dataspace, opAddr)
  return dataspace:getWord(opAddr + 5)
end

function Store:toString(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)
  return string.format("Store $%04X", addr)
end

function Store:asm(dataspace, opAddr)
  local addr = self:addr(dataspace, opAddr)
  return string.format([[
    lda z:1, X  ; 2 bytes
    inx         ; 1 byte
    inx         ; 1 byte
    sta a:$%04X ; store address, 3 bytes
  ]], addr)
end

-- Add words to the current colon defintion
local function compile(names)
  local first = 0
  local last = 0
  while true do
    first, last = string.find(names, "%S+", last)
    if first == nil then
      break
    end
    local name = string.sub(names, first, last)
    local callAddr = getCodeDictionary():findAddr(name)
    assert(callAddr, "Couldn't find " .. name)
    compileCall(callAddr)
    last = last + 1
  end
end

-- Adds a native word to the current code bank.
local function addNativeToCodeBank(entry)
  -- TODO: label is not actually a part of Dataspace.Entry, but we leave it in
  -- so further calls in addNative retain it. This isn't great, but I like only
  -- having one arg to this fn so I can pass named arguments. Maybe I just have
  -- two args, with the first one being the entry and the second being options?
  local label = entry.label or Dataspace.defaultLabel(entry.name)
  -- Native fns are unsized, so they don't affect/use HERE.
  local addr = dataspace:compileUnsized(Dataspace.Native:new(entry))
  -- TODO: It would be great if we could stop associating addresses with unsized
  -- entries, but currently we rely on being able to refer to them by address
  -- until the assembly actually happens and they are turned into labels.
  dataspace:setCodeLabel(addr, label)
  -- Only the lower 16 bits of the address.
  local dictEntry = getCodeDictionary():add(entry.name, label, localBits(addr))
  -- TCO is enabled by default.
  dictEntry.tcoEnabled = entry.tcoEnabled == nil or entry.tcoEnabled
end

-- Adds a native word to every bank.
-- Table should have at least name and runtime specified.
local function addNative(entry)
  local originalCodeBank = dataspace:getCodeBank()
  -- TODO: Maybe only specific banks?
  for bank=0,NUM_BANKS-1 do
    dataspace:setCodeBank(bank)
    addNativeToCodeBank(entry)
  end
  dataspace:setCodeBank(originalCodeBank)
end

-- Make a variable that is easily accessible to Lua and the SNES.
-- Returns the dataspace address of the variable contents.
local function makeSystemVariable(name)
  local native = Dataspace.Native:new{
    name=name,
    label=Dataspace.defaultLabel(name),
  }
  addNative(native)

  local originalBank = dataspace:getDataBank()
  dataspace:setDataBank(Dataspace.LOWRAM_BANK)
  -- TODO: Should this be masked?
  local dataaddr = dataspace:getDataHere()
  dataspace:addWord(0)
  dataspace:setDataBank(originalBank)

  -- TODO: Can we just reuse/share CONSTANT for this?
  native.runtime = function()
    dataStack:push(dataaddr)
    rts()
  end
  native.asm = function() return string.format([[
    dex
    dex
    ; Load address.
    lda #$%04X
    sta z:1, X
    rts
  ]], dataaddr) end
  return dataaddr
end

makeSystemVariable("STATE")
local debugAddr = makeSystemVariable("DEBUG")

if verboseMode then
  dataspace:setWord(debugAddr, 0xFFFF)
else
  dataspace:setWord(debugAddr, 0x0)
end

local function debugging()
  return dataspace:getWord(debugAddr) ~= 0
end

addNative{name="CODE", label="_CODE", runtime=function()
  local name = input:word()
  local asm = input:untilToken("END%-CODE")
  assert(asm)
  addNativeToCodeBank{
    name = name,
    asm = function(dataspace) return asm end,
  }
  rts()
end}

addNative{name="BANK@", label="_BANK_FETCH", runtime=function()
  dataStack:push(dataspace:getDataBank())
  rts()
end,
asm=function() return [[
  A8
  phb
  pla
  A16
  and #$FF
  PUSH_A
  rts
]] end}

addNative{name="BANK!", label="_BANK_STORE", runtime=function()
  dataspace:setDataBank(dataStack:pop())
  rts()
end,
asm=function() return [[
  POP_A
  A8
  pha
  plb
  A16
  rts
]] end}

addNative{name="CBANK@", label="_CBANK_FETCH", runtime=function()
  dataStack:push(dataspace:getCodeBank())
  rts()
end}

addNative{name="CBANK!", label="_CBANK_STORE", runtime=function()
  dataspace:setCodeBank(dataStack:pop())
  rts()
end}

addNative{name="PHK", label="_PHK", runtime=function()
  dataStack:push((ip >> 16) & 0xFF)
  rts()
end,
asm=function() return [[
  A8
  phk
  pla
  A16
  and #$FF
  PUSH_A
  rts
]] end}

addNative{name="LOWRAM", runtime=function()
  dataStack:push(Dataspace.LOWRAM_BANK)
  rts()
end}

addNative{name="HERE", runtime=function()
  dataStack:push(localBits(dataspace:getDataHere()))
  rts()
end}

addNative{name="CODEHERE", runtime=function()
  dataStack:push(localBits(dataspace:getCodeHere()))
  rts()
end}

-- All datatypes are one cell in Lua, but varying sizes on the SNES.
addNative{name="CHARS", runtime=function()
  -- Noop.
  rts()
end,
asm=function() return [[
  rts
]] end}

addNative{name="CELLS", runtime=function()
  dataStack:push(dataStack:pop() * 2)
  rts()
end,
asm=function() return [[
  asl z:1, X
  rts
]] end}

addNative{name="ADDRS", runtime=function()
  dataStack:push(dataStack:pop() * 2)
  rts()
end,
asm=function() return [[
  clc
  lda z:1, X
  asl A
  adc z:1, X
  sta z:1, X
  rts
]] end}

addNative{name="DATASPACE", runtime=function()
  dataspace:print(outputs)
  rts()
end}

addNative{name="DEPTH", runtime=function()
  dataStack:push(dataStack:entries())
  rts()
end,
asm=function() return [[
  txa
  eor #$FFFF
  inc A
  clc
  adc #DATA_STACK_ADDR
  lsr ; 2 bytes per cell
  PUSH_A
  rts
]] end}

addNative{name=".S", label="_DOT_S", runtime=function()
  dataStack:print(outputs)
  rts()
end}

local function stacktrace()
  local calls = {}
  local i = #returnStack - 1
  while i > 0 do
    -- Treat everything (potentially incorrectly) as 2-byte addresses.
    -- Subtract 2 to go from return_address-1 to the start of the Call.
    local address = ((returnStack[i] << 8) | returnStack[i+1]) - 2
    local callString = "{unstringable}"
    -- TODO: This is not correct when the bank has switched.
    if dataspace[address] then
      callString = dataspace[address]:toString(dataspace, address) or "{unstringable}"
    end
    table.insert(calls, string.format("$%04X: %s\n", address, callString))
    i = i - 2
  end
  return table.concat(calls)
end

addNative{name="STACKTRACE", runtime=function()
  infos:write(stacktrace())
  rts()
end}

addNative{name="C,", label="_C_COMMA", runtime=function()
  dataspace:addByte(dataStack:pop() & 0xFF)
  rts()
end}

addNative{name=",", label="_COMMA", runtime=function()
  dataspace:addWord(dataStack:pop())
  rts()
end}

addNative{name="A.,", label="_A_COMMA", runtime=function()
  -- TODO: Zero top byte? Or error?
  dataspace:addAddress(dataStack:popDouble())
  rts()
end}

-- Set the XT for the latest word to start a docol at addr
-- TODO: How will this work on the SNES?
addNative{name="XT!", label="_XT_STORE", runtime=function()
  local addr = dataStack:pop()
  -- Update the Rts to instead jump to the code after DODOES.
  -- CREATEd word looks like:
  --   lda $1234 ; dataspace address, 3 byte instruction
  --   dex ; 1 byte
  --   dex ; 1 byte
  --   sta z:1, x ; 2 bytes
  --   rts ; 1 byte opcode, we want this addr
  local dictEntry = getCodeDictionary():latest()
  -- Can no longer inline easily because of the lack of an Rts.
  -- TODO: Make this inline-able.
  dictEntry.canInline = false
  local rtsAddress = dictEntry.addr + 3 + 1 + 1 + 2
  dataspace[rtsAddress] = Jump:new()
  -- TODO: setLocalWord?
  dataspace:setWord(rtsAddress + 1, addr)
  rts()
end}

addNative{name="CREATE", runtime=function()
  local name = input:word()
  local label = Dataspace.defaultLabel(name)
  local dictEntry = getCodeDictionary():add(name, label, localBits(dataspace:getCodeHere()))
  dictEntry.canInline = true
  dataspace:labelCodeHere(label)
  -- The value of the Lit is 1 byte into the assembly.
  -- Need to wait to set this until after we're done compiling the execution
  -- behavior because data ptr and code ptr might be using the same bank.
  local dataAddrAddr = dataspace:getCodeHere() + 1
  compileLit(0)
  compileRts()
  -- Compile a filler word so when we fill in with XT! later we don't have to
  -- resize.
  dataspace:compileWord(0x1234)
  -- TODO: Should this be masked? It should at least only ever be within this
  -- bank.
  dataspace:setWord(dataAddrAddr, dataspace:getDataHere())
  rts()
end}

addNative{name="CONSTANT", runtime=function()
  local name = input:word()
  local value = dataStack:pop()
  local label = Dataspace.defaultLabel(name)
  local entry = getCodeDictionary():add(name, label, localBits(dataspace:getCodeHere()))
  entry.canInline = true
  dataspace:labelCodeHere(label)
  compileLit(value)
  compileRts()
  rts()
end}

local function addColonWithLabel(name, label)
  dataspace:labelCodeHere(label)
  return getCodeDictionary():add(name, label, localBits(dataspace:getCodeHere()))
end

local function addColon(name)
  return addColonWithLabel(name, Dataspace.defaultLabel(name))
end

addNative{name="CREATEDOCOL", runtime=function()
  local name = input:word()
  addColon(name)
  rts()
end}

addNative{name="ALLOT", runtime=function()
  dataspace:allotDataBytes(dataStack:pop())
  rts()
end}

-- TODO: Maybe this should compile an RTS instead?
addNative{name="EXIT", tcoEnabled=false, runtime=function()
  returnStack:popWord()
  rts()
end,
asm=function() return [[
  ; Remove the caller's return address (2 bytes) and return.
  tsa
  inc A
  inc A
  tas
  rts
]] end}

addNative{name=".", label="_DOT", runtime=function()
  outputs:write(dataStack:pop() .. "\n")
  rts()
end}

addNative{name="BYE", runtime=function()
  infos:write("WE DONE!" .. "\n")
  running = false
  rts()
end}

addNative{name="ABORT", runtime=function()
  infos:write("ABORTED!" .. "\n")
  dataspace:print(dumpFile)
  dumpFile:write(" == data ==\n")
  dataStack:print(dumpFile)
  dumpFile:write(" == return ==\n")
  returnStack:print(dumpFile)
  infos:write("Stacktrace:\n")
  infos:write(stacktrace())
  assert(nil)
  rts()
end}

addNative{name="EMIT", runtime=function()
  outputs:write(string.char(dataStack:pop()))
  rts()
end}

local wordBufferAddr
local wordBufferSize
do
  local originalBank = dataspace:getDataBank()
  dataspace:setDataBank(Dataspace.LOWRAM_BANK)
  wordBufferAddr = dataspace:getDataHere()
  wordBufferSize = 32
  -- Currently allocating this in ROM, but if we move the interpreter to the
  -- SNES then it should be in RAM (probably high-ram).
  dataspace:addWord(0)
  dataspace:allotDataBytes(wordBufferSize)
  dataspace:setDataBank(originalBank)
end

local function setWordBuffer(str)
  local length = string.len(str)
  assert(length < wordBufferSize, "Strings length too large: " .. str)
  dataspace:setWord(wordBufferAddr, length)
  for i=1,length do
    -- TODO: setLocalByte?
    dataspace:setByte(wordBufferAddr + 1 + i, string.byte(string.sub(str, i, i)))
  end
end

local function getWordWithCount(localAddr, count)
  local str = ""
  for i=0,count-1 do
    -- TODO: Should this actually be getLocalByte? Wrap at end of bank?
    str = str .. string.char(dataspace:getLocalByte(localAddr + i))
  end
  return str
end

local function getCountedWord(localAddr)
  local count = dataspace:getLocalWord(localAddr)
  return getWordWithCount(localAddr + 2, count)
end

addNative{name="WORD", runtime=function()
  setWordBuffer(input:word() or "")
  dataStack:push(wordBufferAddr)
  rts()
end}

addNative{name="KEY", runtime=function()
  dataStack:push(input:key())
  rts()
end}

addNative{name="PRINT-LINE", runtime=function()
  outputs:write(input:topSource().line)
  rts()
end}

addNative{name="FILENAME", runtime=function()
  setWordBuffer(input:topSource().name)
  -- TODO: Should this be getLocalWord?
  local count = dataspace:getWord(wordBufferAddr)
  local addr = wordBufferAddr + 2
  dataStack:push(addr)
  dataStack:push(count)
  rts()
end}

addNative{name="LINE#", runtime=function()
  dataStack:push(input:topSource().lineNo)
  rts()
end}

addNative{name="INCLUDE", runtime=function()
  local filename = input:word()
  input:include(filename)
  rts()
end}

addNative{name="REQUIRE", runtime=function()
  local filename = input:word()
  input:require(filename)
  rts()
end}

addNative{name="TYPE", runtime=function()
  local count = dataStack:pop()
  local localAddr = dataStack:pop()
  outputs:write(getWordWithCount(localAddr, count))
  rts()
end}

-- FIND the provided word in the current code bank's dictionary, pushing its XT
-- onto the stack.
-- Can probably be written in Forth? Though not interpreted-Forth.
addNative{name="FIND", runtime=function()
  local wordLocalAddress = dataStack:pop()
  local word = getCountedWord(wordLocalAddress)
  local dictEntry = getCodeDictionary():find(word)
  if not dictEntry then
    dataStack:push(wordLocalAddress)
    dataStack:push(0)
  elseif dictEntry.immediate then
    dataStack:push(dictEntry.addr)
    dataStack:push(1)
  else
    dataStack:push(dictEntry.addr)
    dataStack:push(0xFFFF)
  end
  rts()
end}

-- Non-standard. Returns TRUE or FALSE at the top of the stack.
addNative{name=">NUMBER", label="_TO_NUMBER", runtime=function()
  local strLocalAddress = dataStack:pop()
  local str = getCountedWord(strLocalAddress)
  local number = tonumber(str)
  if number == nil then
    dataStack:push(0)
    -- Failed.
    dataStack:push(0)
    rts()
    return
  end

  if number > 0xFFFF or number < -0x8000 then
    dataStack:push(0)
    -- Failed.
    dataStack:push(0)
    rts()
    return
  end

  dataStack:push(toUnsigned(number))
  dataStack:push(0xFFFF)
  rts()
end}

-- Returns TRUE or FALSE at the top of the stack, and the parsed address below
-- that.
addNative{name=">ADDRESS", label="_TO_ADDRESS", runtime=function()
  local strLocalAddress = dataStack:pop()
  local maybeAddress = getCountedWord(strLocalAddress)
  if string.sub(maybeAddress, 1, 1) ~= "$" then
    dataStack:pushDouble(0)
    -- Failed.
    dataStack:push(0)
    rts()
    return
  end

  local address = tonumber(string.sub(maybeAddress, 2), 16)
  if address == nil then
    dataStack:pushDouble(0)
    -- Failed.
    dataStack:push(0)
    rts()
    return
  end

  if address > 0xFFFFFF or address < 0 then
    dataStack:pushDouble(0)
    -- Failed.
    dataStack:push(0)
    rts()
    return
  end

  dataStack:pushDouble(address)
  dataStack:push(0xFFFF)
  rts()
end}

addNative{name="DUP", runtime=function()
  dataStack:push(dataStack:top())
  rts()
end,
asm=function() return [[
  lda z:1,X
  PUSH_A
  rts
]] end}

addNative{name="2DUP", runtime=function()
  local double = dataStack:topDouble()
  dataStack:pushDouble(double)
  rts()
end,
asm=function() return [[
  dex
  dex
  dex
  dex
  lda z:5, X
  sta z:1, X
  lda z:7, X
  sta z:3, X
  rts
]] end}

addNative{name="DROP", runtime=function()
  dataStack:pop()
  rts()
end,
asm=function() return [[
  inx
  inx
  rts
]] end}

addNative{name="2DROP", runtime=function()
  dataStack:popDouble()
  rts()
end,
asm=function() return [[
  inx
  inx
  inx
  inx
  rts
]] end}

addNative{name="SWAP", runtime=function()
  local first = dataStack:pop()
  local second = dataStack:pop()
  dataStack:push(first)
  dataStack:push(second)
  rts()
end,
asm=function() return [[
  ldy z:1, X
  lda z:3, X
  sta z:1, X
  sty z:3, X
  rts
]] end}

addNative{name="2SWAP", runtime=function()
  local first = dataStack:popDouble()
  local second = dataStack:popDouble()
  dataStack:pushDouble(first)
  dataStack:pushDouble(second)
  rts()
end,
asm=function() return [[
  ldy z:1, X
  lda z:5, X
  sta z:1, X
  sty z:5, X
  ldy z:3, X
  lda z:7, X
  sta z:3, X
  sty z:7, X
  
  rts
]] end}

addNative{name="OVER", runtime=function()
  dataStack:push(dataStack[dataStack:entries() - 1])
  rts()
end,
asm=function() return [[
  lda z:3,X
  PUSH_A
  rts
]] end}

local function tryPeephole(xt)
  local word = getCodeDictionary():addrName(xt)
  if word == "@" and dataspace[dataspace:getCodeHere() - Lit:size()].type == "lit" then
    dataspace[dataspace:getCodeHere() - Lit:size()] = Fetch:new()
    return true
  elseif word == "!" and dataspace[dataspace:getCodeHere() - Lit:size()].type == "lit" then
    local litAddr = dataspace:getCodeHere() - Lit:size()
    local storeAddr = dataspace[litAddr]:value(dataspace, litAddr)
    dataspace[litAddr] = Store:new()
    -- TODO: This shouldn't be a constant. Or we should move peephole
    -- optimizations next to the relevant words.
    dataspace:setWord(litAddr + 5, storeAddr)
    assertAddr(dataspace[litAddr]:addr(dataspace, litAddr) == storeAddr, "%s\n", litAddr)
    return true
  end
  return false
end

local function tryInline(xt)
  local dictEntry = getCodeDictionary():findXt(xt)
  if not dictEntry.canInline then
    return false
  end
  local addr = dataspace:getCodeBank() << 16 | dictEntry.addr
  while dataspace[addr].type ~= "rts" do
    dataspace:compile(dataspace[addr])
    -- Note: While different entry types have different sizes (e.g. Rts is one
    -- byte, but Call is 3), they're still divided up byte-by-byte.
    addr = addr + 1
  end
  return true
end

addNative{name="COMPILE,", label="_COMPILE_COMMA", runtime=function()
  local xt = dataStack:pop()
  if not tryPeephole(xt) and not tryInline(xt) then
    compileCall(xt)
  end
  if debugging() then
    local name = getCodeDictionary():addrName(xt) or "missing name"
    infos:write("Compiling " .. name .. "\n")
  end
  rts()
end}

addNative{name="COMPILE,L", label="_COMPILE_COMMA_LONG", runtime=function()
  local xt = dataStack:pop()
  local bank = dataStack:pop()
  local longAddr = bank << 16 | xt
  compileLongCall(longAddr)
  if debugging() then
    local label = dataspace:getLabelAtAddr(longAddr) or "missing label"
    infos:write(string.format("Compiling LongCall to $%06X (label %s)\n", longAddr, label))
  end
  rts()
end}

addNative{name="COMPILE-WORD", label="_COMPILE_WORD", runtime=function()
  dataspace:compileWord(dataStack:pop())
  rts()
end}

addNative{name="COMPILE-CHAR", label="_COMPILE_CHAR", runtime=function()
  dataspace:compileByte(dataStack:pop() & 0xFF)
  rts()
end}

-- Pushes the address of the first character of the string, then the size of the
-- string in bytes.
addNative{name="COUNT", runtime=function()
  local addr = dataStack:pop()
  local length = dataspace:getLocalWord(addr)
  dataStack:push(addr + 2)
  dataStack:push(length)
  rts()
end}

-- Move a 2-byte word from from data stack to the R stack.
addNative{name=">R", label="_TO_R", tcoEnabled=false, runtime=function()
  local holdReturn = returnStack:popWord()
  returnStack:pushWord(dataStack:pop())
  returnStack:pushWord(holdReturn)
  rts()
end,
asm=function() return [[
  ; First, move the return address two bytes back.
  lda 1, S
  pha

  POP_A
  sta 3, S
  rts
]] end}

-- Move a 2-cell address from from data stack to 3-bytes on the R stack.
-- 2 cell addresses store the LSB in the lowest position (so it's pushed onto
-- the stack MSB first)
addNative{name="A.>R", label="_A_TO_R", tcoEnabled=false, runtime=function()
  local holdReturn = returnStack:popWord()
  returnStack:pushAddress(dataStack:popDouble())
  returnStack:pushWord(holdReturn)
  rts()
end,
asm=function() return [[
  ; First transfer the LSB of the address
  A8
  lda 1, X
  pha
  A16
  ; Shift the return address three bytes back.
  lda 2, S
  pha
  ; Now fill in the two MSBs of the address
  lda 2, X
  sta 4, S
  inx
  inx
  inx
  inx

  rts
]] end}

addNative{name="R>", label="_FROM_R", tcoEnabled=false, runtime=function()
  local holdReturn = returnStack:popWord()
  dataStack:push(returnStack:popWord())
  returnStack:pushWord(holdReturn)
  rts()
end,
asm=function() return [[
  ; Move the cell from the return stack
  lda 3, S
  PUSH_A

  ; Now shift the return address
  pla
  sta 1, S

  rts
]] end}

addNative{name="A.R>", label="_A_FROM_R", tcoEnabled=false, runtime=function()
  local holdReturn = returnStack:popWord()
  dataStack:pushDouble(returnStack:popAddress())
  returnStack:pushWord(holdReturn)
  rts()
end,
asm=function() return [[
  dex
  dex
  dex
  dex

  ; Copy the 2 MSBs
  lda 4, S
  sta 2, X
  ; Move the return word
  pla
  sta 2, S
  ; Copy the LSB
  A8
  pla
  sta 1, X
  ; Zero the garbage byte at the end
  stz 4, X
  A16

  rts
]] end}

addNative{name="R@", label="_FETCH_R", tcoEnabled=false, runtime=function()
  local holdReturn = returnStack:popWord()
  dataStack:push(returnStack:topWord())
  returnStack:pushWord(holdReturn)
  rts()
end,
asm=function() return [[
  lda 3, S
  PUSH_A
  rts
]] end}

addNative{name="A.R@", label="_A_FETCH_R", tcoEnabled=false, runtime=function()
  local holdReturn = returnStack:popWord()
  dataStack:pushDouble(returnStack:topAddress())
  returnStack:pushWord(holdReturn)
  rts()
end,
asm=function() return [[
  dex
  dex
  dex
  dex
  ; LSBs
  lda 3, S
  sta z:1, X
  ; MSB
  lda 6, S
  and #$FF
  sta z:3, X

  rts
]] end}

addNative{name="ADDRESS-OFFSET", runtime=function()
  local from = dataStack:pop()
  local to = dataStack:pop()
  local delta = dataspace:getRelativeAddr(from, to)
  assert(delta >= -0x8000 and delta <= 0x7FFF, "Delta out of range: " .. delta)
  dataStack:push(toUnsigned(delta))
  rts()
end}

addNative{name="COMPILE-BRANCH", runtime=function()
  compileBranch(dataStack:pop())
  rts()
end}

addNative{name="COMPILE-BRANCH0", runtime=function()
  compileBranch0(dataStack:pop())
  rts()
end}

-- Takes a local address (2 bytes) off the stack and pushes a 2 byte word.
addNative{name="@", label="_FETCH", runtime=function()
  local localAddr = dataStack:pop()
  dataStack:push(dataspace:getLocalWord(localAddr))
  rts()
end,
asm=function() return [[
  lda (1, X)
  sta 1, X
  rts
]] end}

addNative{name="!", label="_STORE", runtime=function()
  local addr = dataStack:pop()
  local val = dataStack:pop()
  dataspace:setLocalWord(addr, val)
  rts()
end,
asm=function() return [[
  lda 3, X
  sta (1, X)
  inx
  inx
  inx
  inx
  rts
]] end}

-- Takes a local address (2 bytes) off the stack and pushes 1 byte plus a zeroed
-- high byte.
addNative{name="C@", label="_C_FETCH", runtime=function()
  local localAddr = dataStack:pop()
  dataStack:push(dataspace:getLocalByte(localAddr))
  rts()
end,
asm=function() return [[
  A8
  lda (1, X)
  A16
  and #$FF
  sta 1, X
  rts
]] end}

addNative{name="C!", label="_C_STORE", runtime=function()
  local addr = dataStack:pop()
  local val = dataStack:pop()
  dataspace:setLocalByte(addr, val & 0xFF)
  rts()
end,
asm=function() return [[
  lda 3, X
  A8
  sta (1, X)
  A16
  inx
  inx
  inx
  inx
  rts
]] end}

-- TODO: Need a CF@.
-- Takes a far address (2 cells) off the stack and pushes a 1 cell word.
addNative{name="F@", label="_FAR_FETCH", runtime=function()
  local addr = dataStack:popDouble()
  dataStack:push(dataspace:getWord(addr))
  rts()
end,
-- TODO: Does this even work?? Needs tests.
asm=function() return [[
  inx ; Reduce stack size by one byte.
  txa
  tcd
  lda [0]
  sta z:1
  lda #0
  tcd
  rts
]] end}

addNative{name="F!", label="_FAR_STORE", runtime=function()
  local addr = dataStack:popDouble()
  local val = dataStack:pop()
  dataspace:setWord(addr, val)
  rts()
end,
-- TODO: This expects three bytes from the data stack
asm=function() return [[
  txa
  tcd
  adc #5
  tax
  lda z:4 ; Grab the argument.
  sta [1]
  lda #0
  tcd
  rts
]] end}

addNative{name="1+", label="_INCR", runtime=function()
  dataStack:push((dataStack:pop() + 1) & 0xFFFF)
  rts()
end,
asm=function() return [[
  inc z:1, X
  rts
]] end}

addNative{name="DOUBLE+", label="_DOUBLE_INCR", runtime=function()
  dataStack:pushDouble((dataStack:popDouble() + 1) & 0xFFFFFFFF)
  rts()
end,
asm=function() return [[
  inc z:1, X
  beq @carry
  rts
@carry:
  inc z:3, X
  rts
]] end}

-- Inlines a literal into dataspace (e.g. calls LDA #x instead of a word).
-- TODO: LITERAL is the immediate version of this.
addNative{name="COMPILE-LIT", runtime=function()
  compileLit(dataStack:pop())
  rts()
end}

addNative{name="A.LIT", tcoEnabled=false, runtime=function()
  -- return stack should be the next IP, where the literal is located
  local litAddr = returnStack:popWord() + 1
  -- increment the return address to skip the literal
  returnStack:pushWord(litAddr + 2)
  dataStack:pushDouble(dataspace:getAddr(litAddr))
  rts()
end,
-- TODO: calls to A.LIT should be inlined if we use this more often.
asm=function() return [[
  ; Copy the MSB and garbage
  ldy #3
  lda (1, S), Y
  and #$FF
  PUSH_A
  ; Copy the LSBs
  ldy #1
  lda (1, S), Y
  PUSH_A
  lda 1, S
  inc A
  inc A
  inc A
  sta 1, S

  rts
]] end}

addNative{name="EXECUTE", runtime=function()
  local addr = dataStack:pop()
  if debugging() then
    local name = getCodeDictionary():addrName(addr) or "missing name"
    infos:write("EXECUTEing " .. name .. "\n")
  end
  ip = addr
  -- No rts since we're branching.
end,
asm=function() return [[
  POP_A
  dec ; CPU expects return addresses to be one prior to the next IP.
  pha
  ; "return" to the new address. This is faster than an indirect jump, but
  ; maybe confuses Mesen's debugger?
  rts
]] end}

-- ( bank addr -- )
addNative{name="EXECUTEL", runtime=function()
  local localAddr = dataStack:pop()
  local bank = dataStack:pop()
  local longAddr = bank << 16 | localAddr
  if debugging() then
    local dictionary = assert(dictionaries[bank])
    local name = dictionary:addrName(localAddr) or "missing name"
    infos:write("EXECUTEing " .. name .. " in bank " .. bank .. "\n")
  end
  -- Convert the current return address to a long address so the trampoline can
  -- RTL to it after the target word has executed.
  local programBank = bankBits(ip)
  local longReturnAddr = programBank | returnStack:popWord()
  returnStack:pushAddress(longReturnAddr)
  -- Follow the 65c02 behavior of pushing one byte prior to the return address.
  local trampolineAddr = assert(bankTrampolineAddrs[bank]) - 1
  returnStack:pushWord(localBits(trampolineAddr))
  -- Finally, we jump.
  ip = longAddr
  -- No rts since we're branching.
end}

addNative{name="IMMEDIATE", runtime=function()
  getCodeDictionary():latest().immediate = true
  rts()
end}

addNative{name="LABEL", runtime=function()
  local label = input:word()
  local dictEntry = getCodeDictionary():latest()
  dictEntry.label = label
  local longAddr = dataspace:getCodeBank() << 16 | dictEntry.addr
  dataspace:setCodeLabel(longAddr, label)
  rts()
end}

-- Given a return stack entry, push where the inline data for this word is.
--
-- The SNES and Lua diverge a bit on how the inline data is addressed, so this
-- word allows for normalized access.
-- On the 6502, JSR pushes an address that doesn't quite jump past the JSR
-- instruction itself
-- [link](https://retrocomputing.stackexchange.com/questions/19543/why-does-the-6502-jsr-instruction-only-increment-the-return-address-by-2-bytes)
-- Also true for 816's
-- [JSL](https://web.archive.org/web/20250114225959/http://www.6502.org/tutorials/65c816opcodes.html#6.2.2.1),
-- which increments IP by 3 and not the full 4.
addNative{name="INLINE-DATA", runtime=function()
  dataStack:push(localBits(dataStack:pop() + 1))
  rts()
end,
asm=function() return [[
  ; We're one byte behind the inline data.
  inc 1, X
  rts
]] end}

-- TODO: Maybe pull these out into a mathops.lua file?
local function unaryOp(name, label, op, asm)
  addNative{name=name, label=label, runtime=function()
    local a = dataStack:pop()
    dataStack:push(truncWord(op(a)))
    rts()
  end, asm=function() return asm end}
end

unaryOp("NEGATE", "_NEGATE", function(a)
  return -a
end, [[
  lda #0
  sec
  sbc z:1, X
  sta z:1, X
  rts
]])

unaryOp("INVERT", "_INVERT", function(a)
  return ~a
end, [[
  lda #$FFFF
  eor z:1, X
  sta z:1, X
  rts
]])

unaryOp("2*", "_MUL2", function(a)
  return a << 1
end, [[
  asl z:1, X
  rts
]])

unaryOp("2/", "_DIV2", function(a)
  return toSigned(a) // 2
end, [[
  lda z:1, X
  cmp #$8000
  ror z:1, X
  rts
]])

unaryOp("2/TZ", "_DIV2_TOWARDS_ZERO", function(a)
  -- math.modf() splits a float into integer and non-int parts, essentially
  -- flooring towards zero.
  local i, _ = math.modf(toSigned(a)/2)
  return i
end, [[
  lda z:1, X
  cmp #$8000
  bcs :+
  ror z:1, X
  rts
:
  dec
  ror
  inc
  sta z:1, X
  rts
]])

unaryOp("LSR", "_LSR", function(a)
  return a >> 1
end, [[
  lsr z:1, X
  rts
]])

unaryOp("256/", "_DIV256", function(a)
  return toSigned(a) // 256
end, [[
  lda z:1, X
  xba
  bpl :+
  ora #$FF00
  sta z:1, X
  rts
:
  and #$00FF
  sta z:1, X
  rts
]])

unaryOp("256/TZ", "_DIV256_TOWARDS_ZERO", function(a)
  -- math.modf() splits a float into integer and non-int parts, essentially
  -- flooring towards zero.
  local i, _ = math.modf(toSigned(a)/256)
  return i
end, [[
  lda z:1, X
  bmi :+
  xba
  and #$00FF
  sta z:1, X
  rts
:
  ; If negative, we can divide and round towards zero with ((val - 1)>>8 + 1).
  dec
  xba
  ora #$FF00
  inc
  sta z:1, X
  rts
]])

unaryOp("HIBYTE", "_HIBYTE", function(a)
  return (0xFF00 & a) >> 8
end, [[
  lda z:1, X
  xba
  and #$FF
  sta z:1, X
  rts
]])

unaryOp("SWAPBYTES", "_SWAPBYTES", function(a)
  return ((0xFF00 & a) >> 8) | ((0xFF & a) << 8)
end, [[
  lda z:1, X
  xba
  sta z:1, X
  rts
]])

local function binaryOpRt(op)
  return function()
    local b = dataStack:pop()
    local a = dataStack:pop()
    dataStack:push(truncWord(op(a,b)))
    rts()
  end
end

local function binaryOpWithLabel(name, label, op, asmOp)
  addNative{name=name, label=label, runtime=binaryOpRt(op), asm=function() return string.format([[
    lda z:3, X
    %s z:1, X ; Perform computation
    sta z:3, X
    inx
    inx
    rts
  ]], asmOp) end}
end

binaryOpWithLabel("AND", "_AND", function(a,b)
  return a & b
end, "and")

binaryOpWithLabel("OR", "_OR", function(a,b)
  return a | b
end, "ora")

binaryOpWithLabel("XOR", "_XOR", function(a,b)
  return a ~ b
end, "eor")

binaryOpWithLabel("-", "_MINUS", function(a,b)
  return a - b
end, "sec\n  sbc")

binaryOpWithLabel("+", "_PLUS", function(a,b)
  return a + b
end, "clc\n  adc")

addNative{name="SIN", label="_SIN", runtime=function()
  dataStack:push(toUnsigned(math.floor(0x7FFF * math.sin(dataStack:pop() * 2 * math.pi / 0x10000))))
  rts()
end}

addNative{name="*", label="_MULTIPLY", runtime=function()
  dataStack:push(truncWord(dataStack:pop() * dataStack:pop()))
  rts()
end}

local function binaryCmpOp(name, label, op, asmOp)
  addNative{name=name, label=label, runtime=function()
    local b = dataStack:pop()
    local a = dataStack:pop()
    dataStack:push(op(a,b) and 0xFFFF or 0)
    rts()
  end,
  asm=function() return string.format([[
    ldy #$FFFF
    lda z:3, X
    %s
    ldy #$0000
  :
    sty z:3, X
    inx
    inx
    rts
  ]], asmOp) end}
end

binaryCmpOp("=", "_EQ", function(a, b)
  return a == b
end, [[
    sec
    sbc z:1, X
    beq :+
]])

binaryCmpOp("<>", "_NE", function(a, b)
  return a ~= b
end, [[
    sec
    sbc z:1, X
    bne :+
]])

-- Signed comparison tips from
-- http://www.6502.org/tutorials/compare_beyond.html. Not sure why this was such
-- a mind-bend, haha.

binaryCmpOp("<", "_LT", function(a, b)
  return toSigned(a) < toSigned(b)
end, [[
    sec
    sbc z:1, X
    bvc :+
    eor #$8000
  :
    bmi :+
]])

binaryCmpOp("<=", "_LTE", function(a, b)
  return toSigned(a) <= toSigned(b)
end, [[
    sec
    sbc z:1, X
    beq :++
    bvc :+
    eor #$8000
  :
    bmi :+
]])

binaryCmpOp(">", "_GT", function(a, b)
  return toSigned(a) > toSigned(b)
end, [[
    clc
    sbc z:1, X
    bvc :+
    eor #$8000
  :
    bpl :+
]])

binaryCmpOp(">=", "_GTE", function(a, b)
  return toSigned(a) >= toSigned(b)
end, [[
    sec
    sbc z:1, X
    bvc :+
    eor #$8000
  :
    bpl :+
]])

binaryCmpOp("U<", "_UNSIGNED_LT", function(a, b)
  return toUnsigned(a) < toUnsigned(b)
end, [[
    sec
    sbc z:1, X
    bcc :+
]])

binaryCmpOp("U<=", "_UNSIGNED_LTE", function(a, b)
  return toUnsigned(a) <= toUnsigned(b)
end, [[
    sec
    sbc z:1, X
    bcc :+
    beq :+
]])

binaryCmpOp("U>", "_UNSIGNED_GT", function(a, b)
  return toUnsigned(a) > toUnsigned(b)
end, [[
    clc
    sbc z:1, X
    bcs :+
]])

binaryCmpOp("U>=", "_UNSIGNED_GTE", function(a, b)
  return toUnsigned(a) >= toUnsigned(b)
end, [[
    sec
    sbc z:1, X
    bcs :+
]])

addNative{name="COMPILE-RTS", runtime=function()
  compileRts()
  rts()
end}

for bank=0,NUM_BANKS-1 do
  dataspace:setCodeBank(bank)
  addColon("TRUE")
    compileLit(0xFFFF)
    compileRts()

  addColon("FALSE")
    compileLit(0)
    compileRts()

  addColonWithLabel("[", "_LBRACK")
    compile("FALSE STATE !")
    compileRts()
  getCodeDictionary():latest().immediate = true

  addColonWithLabel("]", "_RBRACK")
    compile("TRUE STATE !")
    compileRts()

  local dictEntry = addColonWithLabel("DOES>", "_DOES")
  -- Unlikely that this would ever be TCO'd, but just in case.
  dictEntry.tcoEnabled = false
    compile("R> INLINE-DATA XT!")
    -- Snags the return address, so ends the calling word (CREATEing) early.
    compileRts()

  do
    addColonWithLabel(":", "_COLON")
    compile("CREATEDOCOL ]")
    compileRts()
  end

  do
    addColonWithLabel(";", "_SEMICOLON")
    compile("[ COMPILE-RTS")
    compileRts()
    -- TODO: The word should have been non-visible up to this point.
    getCodeDictionary():latest().immediate = true
  end

  -- Push the inline string address and the length.
  do
    addColonWithLabel("DOS\"", "_DO_SLIT")
    compile("R@ INLINE-DATA DUP")
    compileLit(1)
    compile("CELLS + SWAP @")
    -- ( &str str_len -- )
    -- Now we modify the return address so we skip the length and string.
    compile("DUP CHARS")
    compileLit(1)
    compile("CELLS + R> + >R")
    compileRts()
  end
end
dataspace:setCodeBank(0)

do
  -- TODO: Can we define a simpler QUIT here and then define the real QUIT in
  -- Forth?
  addColon("QUIT")
  local loop = dataspace:getCodeHere()
  -- Grab the length of the counted string with @.
  compile("WORD DUP @")
  local eofBranch = compileForwardBranch0()

  compile("FIND")

  compile("DUP")
  compileLit(0)
  compile("=")
  local wordFoundBranch = compileForwardBranch0()
    -- Not found, try and parse as a number.
    compile("DROP DUP >NUMBER")
    local numberParseErrorBranch = compileForwardBranch0()
    -- String is no longer needed, drop it.
    compile(">R DROP R>")
    -- If we're compiling, compile TOS as a literal.
    compile("STATE @")
    compileBranch0To(loop)
    -- We're compiling, so compile the LITERAL.
    compile("COMPILE-LIT")
    compileBranchTo(loop)

    numberParseErrorBranch.toHere()
    compile("DROP DUP >ADDRESS")
    local addressParseErrorBranch = compileForwardBranch0()
    -- String is no longer needed, drop it.
    compile(">R >R DROP R> R>")
    -- If we're compiling, compile TOS as a literal.
    compile("STATE @")
    compileBranch0To(loop)
    -- LIT the A.LIT so we can A.LIT while we LIT.
    compileXtLit("A.LIT")
    -- Compile A.LIT and then the number.
    compile("COMPILE, A.,")
    compileBranchTo(loop)
  wordFoundBranch.toHere()

  -- Word found, see if we're compiling or interpreting.
  compileLit(0)
  compile("> STATE @ INVERT OR")
  local notImmediateBranch = compileForwardBranch0()
    -- Interpreting, just run the word.
    -- Attach the bank and long jump.
    compile("CBANK@")
    compile("SWAP")
    compile("EXECUTEL")
    compileBranchTo(loop)
  notImmediateBranch.toHere()

  -- else, compiling
  compile("COMPILE,")
  compileBranchTo(loop)

  addressParseErrorBranch.toHere()
  compile("2DROP DUP COUNT TYPE")
  -- Set the data bank to the running program bank (required for S" and TYPE)
  compile("BANK@ PHK BANK!")
  compile("DOS\"")
  dataspace:compileWord(7)
  dataspace:compileByte(string.byte("?"))
  dataspace:compileByte(string.byte("\n"))
  dataspace:compileByte(string.byte("F"))
  dataspace:compileByte(string.byte("I"))
  dataspace:compileByte(string.byte("L"))
  dataspace:compileByte(string.byte("E"))
  dataspace:compileByte(string.byte(" "))
  -- TODO: TYPE here will not work when the data bank is not 0.
  compile("TYPE FILENAME TYPE")
  compile("DOS\"")
  dataspace:compileWord(6)
  dataspace:compileByte(string.byte("\n"))
  dataspace:compileByte(string.byte("L"))
  dataspace:compileByte(string.byte("I"))
  dataspace:compileByte(string.byte("N"))
  dataspace:compileByte(string.byte("E"))
  dataspace:compileByte(string.byte(" "))
  compile("TYPE LINE# . PRINT-LINE")
  -- Reset the bank.
  compile("BANK!")
  compile("ABORT")
  eofBranch.toHere()
  compile("DROP")
  compileRts()
end

ip = dataspace:getCodeHere() -- start on creating QUIT, below
compile("QUIT")
compile("BYE")

if debugging() then
  dataspace:print(dumpFile)
  infos:write(string.format("Dataspace dumped to %s\n", dumpFileName))
  infos:write(string.format("CODEHERE = %s\n", Dataspace.formatAddr(dataspace:getCodeHere())))
  infos:write(string.format("Starting IP at %04X\n", ip))
end

-- The processing loop.
while running do
  -- Capture ip value so instruction can modify the next ip.
  local oldIp = ip
  local instruction = dataspace[oldIp]
  if not instruction then
    dataspace:print(dumpFile)
    infos:write(string.format("Dataspace dumped to %s\n", dumpFileName))
    assertAddr(nil, "Attempted to execute missing cell: %s\n", oldIp)
  end
  if not instruction.runtime then
    dataspace:print(dumpFile)
    infos:write(string.format("Dataspace dumped to %s\n", dumpFileName))
    assertAddr(nil, "Attempted to execute a non-native cell: %s\n", oldIp)
  end

  if debugging() then
    local localDictionary = assert(dictionaryForAddr(oldIp))
    local name = localDictionary:addrName(oldIp) or dataspace[oldIp]:toString(dataspace, oldIp)
    infos:write(string.format("Executing IP = %s (native %s)\n", Dataspace.formatAddr(oldIp), name))
    infos:write(" == data ==\n")
    dataStack:print(infos)
    infos:write(" == return ==\n")
    returnStack:print(infos)
  end

  -- Using xpcall allows us to catch asserts and additionally print out a Forth
  -- stack trace.
  assert(xpcall(instruction.runtime, function(msg)
    errors:write("\nForth stacktrace:\n")
    errors:write(stacktrace())
    errors:write("\nLua stacktrace:\n")
    errors:write(debug.traceback(msg) .. "\n")
    dataspace:print(dumpFile)
    errors:write(string.format("Dataspace dumped to %s\n", dumpFileName))
    return msg
  end, instruction, dataspace, oldIp))
end


if debugging() then
  dataspace:print(dumpFile)
  infos:write(string.format("Dataspace dumped to %s\n", dumpFileName))

  dataStack:print(infos)
end

local output = assert(io.open(arg[2], "w"))
output:write([[
.p816
.i16
.a16
.import not_implemented

.segment "BANK0_UNSIZED"

.include "preamble.inc"

.export _BANK_0__SNES_MAIN
.export _BANK_0__SNES_NMI

]])

dataspace:assembly(output)

dumpFile:close()
