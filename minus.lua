#!/usr/bin/env lua
-- minus.lua — интерпретатор Minus 5.0 (Build 2)
-- Запуск:  lua minus.lua program.minus [args...]
-- Встраивание: local minus = require "minus"

local minus = {}

local I = {}

-- ===========================================================================
-- API хоста (резервирование и режимы)
-- ===========================================================================

minus.commands   = {}   -- зарезервированные имена команд
minus.tables     = {}
minus.functions  = {}
minus.blocks     = {}
minus.types      = {}   -- зарезервированные имена типов (createType)
minus.operations = {}   -- зарезервированные имена операций (co)
minus.endCommands = {}  -- дополнительные команды хоста, завершающиеся end;
minus.ignoreMarker = {} -- команды, в которых #pipe#/#semi# не заменяются
minus.manual  = false   -- режим контроля: каждая команда сначала проходит hook
minus.infinityLimit = 100000
minus.baseDir   = ""
minus.hook = nil        -- function(cmdText, node|nil) -> true|false

local hostTypes = {}    -- name -> function(args) -> map (minusType)
local hostOps   = {}    -- name -> function(a, b) -> value (minusOperation)

-- инжектируемые хуком ввода-вывода и загрузки библиотек (для MinOs и тестов)
local ioReader, libLoader = nil, nil
function minus.setReader(fn) ioReader = fn end
function minus.setLibraryLoader(fn) libLoader = fn end

-- Минус-тип от хоста: minus.minusType(name, ctor)
function minus.minusType(name, ctor) hostTypes[name] = ctor end
-- Минус-операция от хоста: minus.minusOperation(name, fn)
function minus.minusOperation(name, fn) hostOps[name] = fn end

-- ===========================================================================
-- Базовые сущности и встроенные команды
-- ===========================================================================

local BUILTIN = {}
for _, c in ipairs({
  "cv","set","ct","tab","tl","fl","vl","bl","cf","fft","bn","b",
  "write","get","if","else","end","for","inf","skip","stop","stopProgram",
  "block","control","createType","co","createOperation","add","delete",
  "return","function.call","function.get","variable.get","variable.control",
  "table.add","table.del","table.free","table.compress","table.get",
  "vn","tn","fn","tyn","on","void","true","false","vt","transform",
}) do BUILTIN[c] = true end

-- ===========================================================================
-- Значения
--   типы: text, number, bool, symbol, void; ссылки: vl/tl/fl/bl;
--   vt (ассоциативная таблица), table (копия списка)
-- ===========================================================================

local VOID = { t = "void" }

local function VText(s)   return { t = "text",   v = s } end
local function VNum(n)    return { t = "number", v = n } end
local function VBool(b)   return { t = "bool",   v = b } end
local function VSym(s)    return { t = "symbol", v = s } end
local function VTabRef(n) return { t = "tl",     v = n } end
local function VFuncRef(n)return { t = "fl",     v = n } end
local function VBlkRef(n) return { t = "bl",     v = n } end
local function VTab(list) return { t = "table",  v = list } end
local function VVt(map)   return { t = "vt",     v = map } end

local function utf8len(s)
  local _, n = s:gsub("[\0-\127\194-\253][\128-\191]*", "")
  return n
end

local function tonumber_str(s)
  if type(s) ~= "string" then return nil end
  if s:match("^%-?%d+$") or s:match("^%-?%d+%.%d+$") then return tonumber(s) end
  return nil
end

-- литерал из пайпов: число / bool / void / одиночный символ (symbol) / text
-- маркеры #pipe#/#semi# заменяются здесь (кроме minus.ignoreMarker)
local function parseLiteral(s)
  if not (I.currentCmd and minus.ignoreMarker[I.currentCmd]) then
    s = s:gsub(" #pipe# ", "|")
    s = s:gsub(" #semi# ", ";")
  end
  if s == "void" then return VOID end
  local n = tonumber_str(s)
  if n then return VNum(n) end
  if s == "true" then return VBool(true) end
  if s == "false" then return VBool(false) end
  if utf8len(s) == 1 then return VSym(s) end
  return VText(s)
end

local function numToStr(n)
  if n == math.floor(n) and math.abs(n) < 2^53 then
    return string.format("%d", n)
  end
  return tostring(n)
end

local function valToStr(v)
  if not v then return "" end
  local t = v.t
  if t == "void" then return "" end
  if t == "number" then return numToStr(v.v) end
  if t == "bool" then return v.v and "true" or "false" end
  if t == "table" then
    local parts = {}
    for _, e in ipairs(v.v) do
      parts[#parts+1] = (e and e.t == "void") and "void" or valToStr(e)
    end
    return "{" .. table.concat(parts, " ") .. "}"
  end
  if t == "vt" then
    local keys = {}
    for k in pairs(v.v) do keys[#keys+1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
      parts[#parts+1] = k .. "=" .. valToStr(v.v[k])
    end
    return "{" .. table.concat(parts, "; ") .. "}"
  end
  if t == "tl" then return "tl|" .. v.v .. "|" end
  if t == "fl" then return "fl|" .. v.v .. "|" end
  if t == "bl" then return "bl|" .. v.v .. "|" end
  return tostring(v.v)
end

local function truthy(v)
  if not v then return false end
  if v.t == "void" then return false end
  if v.t == "bool" then return v.v end
  return true
end

-- transform void: text/symbol = пробел, number = 0, bool = false
local function transformVoid(v, other)
  if v.t ~= "void" then return v end
  local ot = other and other.t or "text"
  if ot == "number" then return VNum(0) end
  if ot == "bool" then return VBool(false) end
  return VSym(" ")
end

-- ===========================================================================
-- Парсер: программа, команды, маркеры, AST
-- ===========================================================================

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- отделяет _MINUS PROGRAM/LIBRARY имя ... _END_
local function extractProgram(src)
  local kind, name, body, line0
  local pos = 1
  while true do
    local i = src:find("_MINUS", pos, true)
    if not i then break end
    local lineStart = src:sub(1, i - 1)
    local nl = lineStart:match(".*\n")
    lineStart = nl and lineStart:sub(#nl + 1) or lineStart
    if trim(lineStart) == "" then
      local eol = src:find("\n", i, true) or (#src + 1)
      local header = trim(src:sub(i, eol - 1))
      kind, name = header:match("^_MINUS%s+(%S+)%s+([%w_]+)$")
      if kind then
        local send = src:find("\n_END_%s*$", eol) or src:find("\n_END_\n", eol, true)
        if not send then
          -- поиск строки _END_
          send = nil
          local p = eol + 1
          while p <= #src do
            local e2 = src:find("\n", p, true) or (#src + 1)
            if trim(src:sub(p, e2 - 1)) == "_END_" then send = p; break end
            p = e2 + 1
          end
        end
        if send then
          local sendEol = src:find("\n", send, true) or (#src + 1)
          body = src:sub(eol + 1, send - 1)
          line0 = 1 + select(2, src:sub(1, eol):gsub("\n", ""))
          local rest = src:sub(sendEol + 1)
          return kind, name, body, line0, rest
        end
        return "unterminated", name, nil, nil, nil
      end
    end
    pos = i + 6
  end
  return nil, nil, src, 1, nil
end

-- разбивка тела на команды по ';' вне пайпов
local function splitCommands(body, line0, errs)
  line0 = line0 or 1
  local cmds, buf, inPipe, line = {}, {}, false, line0
  local startLine = line0
  for i = 1, #body do
    local c = body:sub(i, i)
    if c == "\n" then line = line + 1 end
    if c == "|" then
      inPipe = not inPipe
      buf[#buf+1] = c
    elseif c == ";" and not inPipe then
      cmds[#cmds+1] = { text = trim(table.concat(buf)), line = startLine }
      buf = {}
      startLine = line
    else
      buf[#buf+1] = c
    end
  end
  local rest = trim(table.concat(buf))
  if rest ~= "" then
    if inPipe then errs[#errs+1] = { line = line, message = "незакрытый пайп |" } end
    cmds[#cmds+1] = { text = rest, line = line }
  end
  return cmds
end

-- замена маркеров: строго через пробел с обеих сторон
local function replaceMarkers(text, cmdWord)
  if cmdWord and minus.ignoreMarker[cmdWord] then return text end
  text = text:gsub(" #pipe# ", "|")
  text = text:gsub(" #semi# ", ";")
  return text
end

-- разбор на слова с сохранением пайп-групп (|текст с пробелами|)
local function splitArgs(text)
  local ws, cur, inPipe = {}, {}, false
  for i = 1, #text do
    local c = text:sub(i, i)
    if c == "|" then
      inPipe = not inPipe
      cur[#cur+1] = c
    elseif not inPipe and c:match("%s") then
      if #cur > 0 then ws[#ws+1] = table.concat(cur); cur = {} end
    else
      cur[#cur+1] = c
    end
  end
  if #cur > 0 then ws[#ws+1] = table.concat(cur) end
  return ws
end

local OPENERS = {
  ["if"] = true, ["for"] = true, inf = true, cf = true, block = true,
  createType = true, co = true, createOperation = true,
}

local function isOpen(head)
  return OPENERS[head] or minus.endCommands[head] ~= nil
end

local function firstWord(text)
  return text:match("^([^%s|]+)")
end

-- построение AST; возвращает nodes, nextPos, tag("else")
local function buildAST(cmds, pos, stopAtEnd, errs)
  local nodes = {}
  while pos <= #cmds do
    local c = cmds[pos]
    local text = c.text
    local head = firstWord(text) or ""
    if head == "end" then
      if stopAtEnd then return nodes, pos, "end" end
      errs[#errs+1] = { line = c.line, message = "end; без открывающей команды" }
      pos = pos + 1
    elseif head == "else" then
      if stopAtEnd then return nodes, pos, "else" end
      errs[#errs+1] = { line = c.line, message = "else; вне if" }
      pos = pos + 1
    elseif isOpen(head) then
      local body, npos, tag = buildAST(cmds, pos + 1, true, errs)
      local els = nil
      if tag == "else" then
        if head ~= "if" then
          errs[#errs+1] = { line = cmds[npos].line, message = "else; допустим только в if" }
        end
        els, npos, tag = buildAST(cmds, npos + 1, true, errs)
      end
      if tag ~= "end" then
        errs[#errs+1] = { line = c.line, message = "блок '" .. head .. "' не закрыт end;" }
      end
      nodes[#nodes+1] = { kind = "blk", op = head, text = text,
                          body = body, els = els, line = c.line }
      pos = npos + 1
    else
      nodes[#nodes+1] = { kind = "cmd", text = text, line = c.line }
      pos = pos + 1
    end
  end
  if stopAtEnd then errs[#errs+1] = { line = cmds[#cmds] and cmds[#cmds].line or 1,
    message = "неожиданный конец кода: ожидался end;" } end
  return nodes, pos, nil
end

-- ===========================================================================
-- Окружение (программа / изолированная библиотека)
-- ===========================================================================

local function newEnv(name, kind)
  return {
    name = name, kind = kind,
    vars = {}, tabs = {}, funcs = {}, blocks = {}, types = {}, ops = {},
    twins = {}, -- близнец -> оригинал
  }
end

-- ===========================================================================
-- Интерпретатор: состояние
-- ===========================================================================

local function resetState()
  I.env = newEnv("program", "PROGRAM")
  I.libs = {}
  I.stopCount = 0
  I.skipCount = 0
  I.signal = nil       -- {type="return"|"stop", value=...}
  I.stopValue = VOID
  I.out = {}
end

-- вывод: хук писателя (тесты/встраивание) либо stdout + capture
local function emit(s)
  I.out[#I.out+1] = s
  if _G._minusWriter then
    _G._minusWriter(s)
  else
    io.write(s)
  end
end

-- ===========================================================================
-- Переменные: чтение/запись, близнецы (control), блоки
-- ===========================================================================

local function resolveTwin(env, name)
  local seen = {}
  while env.twins[name] do
    name = env.twins[name]
    if seen[name] then break end
    seen[name] = true
  end
  return name
end

local function getBlockData(env, blk)
  return env.blocks[blk]
end

local function ensureLocals(ctx)
  if ctx and not ctx.locals then ctx.locals = {} end
  return ctx and ctx.locals or {}
end

-- чтение переменной по имени (dotted: блок.перем)
local function getVar(env, ctx, name)
  if type(name) ~= "string" or name == "" then return nil end
  name = resolveTwin(env, name)
  if name == "b" and not name:find("%.") then
    local blk = ctx and ctx.declBlock
    if blk then
      local B = getBlockData(env, blk)
      if B then return VBlkRef(blk) end
    end
    return VOID
  end
  if name == "void" then return VOID end
  local blk, key = name:match("^(%w+)%.(%w+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B then
      if B.vars[key] ~= nil then return B.vars[key] end
      if B.tabs[key] then return VTabRef(key) end
    end
    return VOID
  end
  if ctx then
    local L = ctx.locals
    if L and L[name] ~= nil then return L[name] end
    if ctx.instance and ctx.instance[name] ~= nil then return ctx.instance[name] end
  end
  return env.vars[name]
end

local function isReservedFor(env, kind, name)
  if name == "b" then return true end
  if BUILTIN[name] then return true end
  if kind == "cmd" and minus.commands[name] then return true end
  if kind == "tab" and minus.tables[name] then return true end
  if kind == "func" and minus.functions[name] then return true end
  if kind == "block" and minus.blocks[name] then return true end
  if kind == "type" and minus.types[name] then return true end
  if kind == "op" and minus.operations[name] then return true end
  return false
end

-- запись переменной; dotted имя пишет в блок
local function setVar(env, ctx, name, value)
  name = resolveTwin(env, name)
  local blk, key = name:match("^(%w+)%.(%w+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B then B.vars[key] = value end
    return
  end
  if ctx then
    local L = ctx.locals
    if L and L[name] ~= nil then L[name] = value; return end
    if ctx.instance then ctx.instance[name] = value; return end
  end
  env.vars[name] = value
end

-- создание (cv/ct): маршрутизация в блок объявления / локаль / глобал
local function declareVar(env, ctx, name, value)
  if isReservedFor(env, "cmd", name) then return end
  local blk, key = name:match("^(%w+)%.(%w+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B then B.vars[key] = value end
    return
  end
  if ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B then B.vars[name] = value end
    return
  end
  if ctx and ctx.instance then ctx.instance[name] = value; return end
  if ctx and ctx.inFunction then ensureLocals(ctx)[name] = value; return end
  env.vars[name] = value
end
local function declareTable(env, ctx, name, list)
  if isReservedFor(env, "tab", name) then return end
  local blk, key = name:match("^(%w+)%.(%w+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B then B.tabs[key] = list end
    return
  end
  if ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B then B.tabs[name] = list end
    return
  end
  env.tabs[name] = list
end

local function getTable(env, ctx, name)
  local blk, key = name:match("^(%w+)%.(%w+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B and B.tabs[key] then return B.tabs[key] end
    return nil
  end
  if ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B and B.tabs[name] then return B.tabs[name] end
  end
  return env.tabs[name]
end

-- ===========================================================================
-- Выражения
-- ===========================================================================

local BINPREC = { ["%"] = 1, ["&"] = 2, ["="] = 3, ["/="] = 3, [">"] = 3,
                  ["<"] = 3, ["+"] = 4, ["-"] = 4, ["*"] = 5, ["/"] = 5, ["^"] = 6 }

-- токенизация: {k="val"|"op"|"word", s=...}
local function tokenizeExpr(s)
  local toks, i, n = {}, 1, #s
  local inPipe, buf = false, nil
  local function flushBuf()
    if buf and #buf > 0 then
      local w = table.concat(buf)
      if BINPREC[w] then toks[#toks+1] = { k = "op", s = w }
      else toks[#toks+1] = { k = "word", s = w } end
    end
    buf = nil
  end
  while i <= n do
    local c = s:sub(i, i)
    if c == "|" then
      if not inPipe then flushBuf(); inPipe = true; buf = {}
      else
        toks[#toks+1] = { k = "val", s = table.concat(buf) }
        buf = nil; inPipe = false
      end
    elseif inPipe then
      buf[#buf+1] = c
    elseif c:match("%s") then
      flushBuf()
    else
      local two = s:sub(i, i + 1)
      if two == "/=" then
        flushBuf(); toks[#toks+1] = { k = "op", s = "/=" }; i = i + 1
      elseif BINPREC[c] then
        flushBuf(); toks[#toks+1] = { k = "op", s = c }
      else
        buf = buf or {}
        buf[#buf+1] = c
      end
    end
    i = i + 1
  end
  if inPipe then toks[#toks+1] = { k = "unclosed" } end
  flushBuf()
  return toks
end

local function isCustomOp(env, word)
  return env.ops[word] ~= nil or hostOps[word] ~= nil
end

local function applyOp(env, op, a, b)
  if op == "+" then
    if a.t == "number" and b.t == "number" then return VNum(a.v + b.v) end
    if (a.t == "number" and b.t == "void") or (a.t == "void" and b.t == "number") then
      local x = (a.t == "number") and a.v or 0
      local y = (b.t == "number") and b.v or 0
      return VNum(x + y)
    end
    local sa = valToStr(transformVoid(a, b))
    local sb = valToStr(transformVoid(b, a))
    return VText(sa .. sb)
  elseif op == "-" or op == "*" or op == "/" then
    local function toNum(v, other)
      v = transformVoid(v, other)
      if v.t == "number" then return v.v end
      if v.t == "bool" then return v.v and 1 or 0 end
      local n = tonumber_str(valToStr(v)) or tonumber(valToStr(v))
      return n or 0
    end
    local x, y = toNum(a, b), toNum(b, a)
    if op == "-" then return VNum(x - y) end
    if op == "*" then return VNum(x * y) end
    if y == 0 then return VNum(0) end
    return VNum(x / y)
  elseif op == "=" then
    if a.t == "void" and b.t == "void" then return VBool(true) end
    if a.t ~= b.t and not (a.t == "text" and b.t == "symbol") and
       not (a.t == "symbol" and b.t == "text") then return VBool(false) end
    return VBool(valToStr(a) == valToStr(b))
  elseif op == "/=" then
    if a.t == "void" and b.t == "void" then return VBool(false) end
    if a.t ~= b.t and not (a.t == "text" and b.t == "symbol") and
       not (a.t == "symbol" and b.t == "text") then return VBool(true) end
    return VBool(valToStr(a) ~= valToStr(b))
  elseif op == ">" or op == "<" then
    local function cmpVal(v, other)
      v = transformVoid(v, other)
      if v.t == "number" then return v.v end
      if v.t == "bool" then return v.v and 1 or 0 end
      return valToStr(v)
    end
    local x, y = cmpVal(a, b), cmpVal(b, a)
    if type(x) == "number" and type(y) == "number" then
      if op == ">" then return VBool(x > y) else return VBool(x < y) end
    end
    if op == ">" then return VBool(tostring(x) > tostring(y))
    else return VBool(tostring(x) < tostring(y)) end
  elseif op == "&" then
    return VBool(truthy(a) and truthy(b))
  elseif op == "%" then
    return VBool(truthy(a) or truthy(b))
  end
  return VOID
end

-- чтение по термину-слову: tab/tl/fl/vl/bl, name.v|key|, name.tab|key|,
-- b./l., vn/tn/fn/bn/tyn/on, true/false/void, числа
local function readWordTerm(env, ctx, word, toks, pos)
  local function peekVal()
    local t = toks[pos]
    if t and t.k == "val" then return t.s, pos + 1 end
    return nil, pos
  end
  if word == "function.call" then
    local nm, np = peekVal()
    if nm then
      local argT = toks[np]
      local arg, np2 = nil, np
      if argT and argT.k == "val" then
        local av = getVar(env, ctx, argT.s)
        arg = (av ~= nil) and av or parseLiteral(argT.s)
        np2 = np + 1
      end
      return callFunction(env, ctx, nm, { arg }), np2
    end
    return VOID, pos
  end
  if word == "void" then return VOID, pos end
  if word == "true" then return VBool(true), pos end
  if word == "false" then return VBool(false), pos end
  if word == "vt" then return VVt({}), pos end
  if word == "vn" or word == "tn" or word == "fn" or word == "bn"
     or word == "tyn" or word == "on" then
    if word == "fn" then return ctx and ctx.func and VText(ctx.func) or VOID, pos end
    if word == "bn" then return ctx and ctx.declBlock and VText(ctx.declBlock) or VOID, pos end
    if word == "tyn" then return ctx and ctx.typ and VText(ctx.typ) or VOID, pos end
    if word == "on" then return ctx and ctx.op and VText(ctx.op) or VOID, pos end
    return VOID, pos -- vn/tn вне контекста чтения
  end
  if word == "l" or word:sub(1, 2) == "l." then
    return VText((ctx and ctx.libName) or env.name), pos
  end
  if word == "b" then
    if ctx and ctx.declBlock then return VBlkRef(ctx.declBlock), pos end
    return VOID, pos
  end
  local prefix, suffix = word:match("^(.-)%.(v)$")
  if not prefix then prefix, suffix = word:match("^(.-)%.(tab)$") end
  if prefix then
    local key, np = peekVal()
    local blk = (prefix == "b") and (ctx and ctx.declBlock) or prefix
    if blk then
      local B = getBlockData(env, blk)
      if B and key then
        if suffix == "v" then
          if B.vars[key] ~= nil then return B.vars[key], np end
          return VOID, np
        else
          if B.tabs[key] then return VTab(copyList(B.tabs[key])), np end
          return VOID, np
        end
      end
    end
    -- vt-поле: value.v|key|
    if key then
      local base
      if prefix == "l" then base = nil
      else base = getVar(env, ctx, prefix) end
      if base and base.t == "vt" then
        local v = base.v[key]
        return (v ~= nil) and v or VOID, np
      end
    end
    return VOID, np
  end
  if word == "tab" or word == "tl" or word == "vl" or word == "fl" or word == "bl" then
    local nm, np = peekVal()
    if not nm then return VOID, pos end
    if word == "tab" then
      local list = getTable(env, ctx, nm)
      if list then return VTab(copyList(list)), np end
      return VOID, np
    elseif word == "tl" then
      return VTabRef(nm), np
    elseif word == "vl" then
      local v = getVar(env, ctx, nm)
      return (v ~= nil) and v or VOID, np
    elseif word == "fl" then
      return VFuncRef(nm), np
    else
      return VBlkRef(nm), np
    end
  end
  local n = tonumber_str(word)
  if n then return VNum(n), pos end
  return VText(word), pos
end

copyList = function(list)
  local out = {}
  if list then
    local maxI = #list
    for k in pairs(list) do
      if type(k) == "number" and k > maxI then maxI = k end
    end
    for i = 1, maxI do out[i] = list[i] end
  end
  return out
end

local function parseTerm(env, ctx, toks, pos)
  local t = toks[pos]
  if not t then return VOID, pos end
  if t.k == "val" then
    local v = getVar(env, ctx, t.s)
    if v ~= nil then return v, pos + 1 end
    return parseLiteral(t.s), pos + 1
  elseif t.k == "word" then
    return readWordTerm(env, ctx, t.s, toks, pos + 1)
  elseif t.k == "op" and t.s == "-" then
    local v, np = parseTerm(env, ctx, toks, pos + 1)
    if v.t == "number" then return VNum(-v.v), np end
    local n = tonumber_str(valToStr(v))
    return n and VNum(-n) or VOID, np
  end
  return VOID, pos + 1
end

local function parseExpr(env, ctx, toks, pos, minPrec)
  local v, p = parseTerm(env, ctx, toks, pos)
  pos = p
  while true do
    local t = toks[pos]
    if not t then break end
    local prec
    if t.k == "op" then prec = BINPREC[t.s]
    elseif t.k == "word" and isCustomOp(env, t.s) then prec = 5
    else break end
    if not prec or prec < minPrec then break end
    local op = t.s
    pos = pos + 1
    local rhs, np = parseExpr(env, ctx, toks, pos, prec + 1)
    pos = np
    if t.k == "op" and t.s == "^" then
      local idx = tonumber_str(valToStr(rhs))
      local e
      if v.t == "table" and idx then
        e = v.v[idx]
      elseif v.t == "tl" and idx then
        local list = getTable(env, ctx, v.v)
        e = list and list[idx] or nil
      end
      v = (e ~= nil) and e or VOID
    elseif t.k == "word" then
      v = callCustomOp(env, ctx, t.s, v, rhs)
    else
      v = applyOp(env, t.s, v, rhs)
    end
  end
  return v, pos
end

local function evalExprStr(env, ctx, s)
  local toks = tokenizeExpr(s or "")
  for _, t in ipairs(toks) do
    if t.k == "unclosed" then return VOID end
  end
  local v = parseExpr(env, ctx, toks, 1, 1)
  return v
end

-- одиночное значение (аргументы for, table.del и т.п.)
local function evalSingle(env, ctx, s)
  return evalExprStr(env, ctx, s)
end

-- ===========================================================================
-- Функции и операции
-- ===========================================================================

function callCustomOp(env, ctx, name, a, b)
  local body = env.ops[name]
  if body then
    local nctx = { locals = { arg1 = a, arg2 = b }, op = name,
                   libName = ctx and ctx.libName, declBlock = ctx and ctx.declBlock }
    execNodes(body, env, nctx)
    if I.signal and I.signal.type == "return" then
      local v = I.signal.value
      I.signal = nil
      return v or VOID
    end
    return VOID
  end
  local fn = hostOps[name]
  if fn then
    local r = fn(a, b)
    return r or VOID
  end
  return VOID
end

function callFunction(env, ctx, name, args)
  local f = env.funcs[name]
  local fenv = env
  if not f then
    local v = getVar(env, ctx, name)
    if v and v.t == "fl" then f = env.funcs[v.v] end
  end
  if not f then
    -- вызов из изолированной библиотеки разрешён, данные — нет:
    -- программа может вызывать функции библиотек, но не видит их переменные
    for _, lenv in pairs(I.libs) do
      if lenv.funcs[name] then f = lenv.funcs[name]; fenv = lenv; break end
    end
  end
  if not f then return VOID end
  local nctx = { locals = {}, func = name, declBlock = f.declBlock,
                 libName = f.lib }
  if args and #args > 0 then
    if #args == 1 then nctx.locals["arg"] = args[1] end
    for i2, a in ipairs(args) do nctx.locals["arg" .. i2] = a end
  end
  execNodes(f.body, fenv, nctx)
  if I.signal and I.signal.type == "return" then
    local v = I.signal.value
    I.signal = nil
    return v or VOID
  end
  return VOID -- stop-сигнал остаётся в I.signal и уходит наверх
end

-- ===========================================================================
-- Типы (createType / minusType)
-- ===========================================================================

local function collectTypeFields(body)
  local fields = {}
  for _, node in ipairs(body) do
    if node.kind == "cmd" then
      local f = node.text:match("^cv%s+|([^|]+)|")
      if f then fields[#fields+1] = f end
    end
  end
  return fields
end

local function instantiateType(env, ctx, name, args)
  local def = env.types[name]
  if def then
    local map = {}
    for _, f in ipairs(def.fields) do map[f] = VOID end
    local nctx = { locals = {}, instance = map, typ = name,
                   libName = ctx and ctx.libName, declBlock = ctx and ctx.declBlock }
    execNodes(def.body, env, nctx)
    I.signal = nil -- return |true|; — маркер завершения типа
    return VVt(map)
  end
  local ctor = hostTypes[name]
  if ctor then
    local ok, map = pcall(ctor, args or {})
    if ok and type(map) == "table" then return VVt(map) end
    return VVt({})
  end
  return nil
end

-- ===========================================================================
-- Исполнение команд
-- ===========================================================================

local function pipeVal(w)
  if not w then return nil end
  return w:match("^|(.*)|$")
end

local function afterKeyword(text, kw)
  return trim(text:sub(#kw + 1))
end

local function declareFunction(env, ctx, name, body)
  if isReservedFor(env, "func", name) then return end
  local blk = name:match("^(%w+)%.")
  env.funcs[name] = { body = body, declBlock = blk or ctx and ctx.declBlock,
                      lib = ctx and ctx.libName }
end

local function execNode(node, env, ctx)
  if minus.hook then
    local handled = minus.hook(node.text, node)
    if handled and node.kind == "cmd" then return end
  end
  if node.kind == "blk" then
    local op = node.op
    if op == "if" then
      local cond = evalExprStr(env, ctx, afterKeyword(node.text, "if"))
      if truthy(cond) then execNodes(node.body, env, ctx)
      elseif node.els then execNodes(node.els, env, ctx) end
    elseif op == "for" then
      ensureLocals(ctx)
      local vals = {}
      for _, t in ipairs(tokenizeExpr(afterKeyword(node.text, "for"))) do
        if t.k == "val" then vals[#vals+1] = t.s end
      end
      local function bound(i)
        local v = (vals[i] ~= nil) and getVar(env, ctx, vals[i]) or nil
        if v == nil and vals[i] then v = parseLiteral(vals[i]) end
        return (v and tonumber_str(valToStr(v))) or 0
      end
      local from, to = bound(1), bound(2)
      local i, j = from, to
      local count = 0
      while i <= j do
        if I.stopCount > 0 then I.stopCount = I.stopCount - 1; break end
        if I.skipCount > 0 then
          I.skipCount = I.skipCount - 1
        else
          local prevIt = ctx.locals["it"]
          ctx.locals["it"] = VNum(i)
          execNodes(node.body, env, ctx)
          ctx.locals["it"] = prevIt
        end
        if I.signal then return end
        i = i + 1
        count = count + 1
        if count > minus.infinityLimit then break end
      end
      I.skipCount = 0 -- незавершённый skip поглощается циклом
    elseif op == "inf" then
      ensureLocals(ctx)
      local count = 0
      while true do
        if I.stopCount > 0 then I.stopCount = I.stopCount - 1; break end
        if I.skipCount > 0 then
          I.skipCount = I.skipCount - 1
        else
          execNodes(node.body, env, ctx)
        end
        if I.signal then return end
        count = count + 1
        if count >= minus.infinityLimit then break end
      end
      I.skipCount = 0 -- незавершённый skip поглощается циклом
    elseif op == "cf" then
      local name = pipeVal(splitArgs(afterKeyword(node.text, "cf"))[1])
      if name then declareFunction(env, ctx, name, node.body) end
    elseif op == "fft" then
      local ws = splitArgs(afterKeyword(node.text, "fft"))
      local name = pipeVal(ws[1])
      local codeVar = ws[2] and ws[2]:match("^v|(.*)|$")
      if name and codeVar then
        local src = getVar(env, ctx, codeVar)
        local text = src and valToStr(src) or ""
        local errs = {}
        local cmds = splitCommands(text, 1, errs)
        local body = buildAST(cmds, 1, false, errs)
        declareFunction(env, ctx, name, body)
      end
    elseif op == "block" then
      local name = pipeVal(splitArgs(afterKeyword(node.text, "block"))[1])
      if name and not isReservedFor(env, "block", name) and not env.blocks[name] then
        env.blocks[name] = { vars = {}, tabs = {} }
        local nctx = {}
        for k, v in pairs(ctx) do nctx[k] = v end
        nctx.inBlockDecl = name
        nctx.declBlock = name
        for _, n2 in ipairs(node.body) do
          if n2.kind == "cmd" then execNode(n2, env, nctx)
          elseif n2.kind == "blk" and (n2.op == "cf" or n2.op == "fft") then
            execNode(n2, env, nctx)
          end
          -- код и вложенные block внутри блока не выполняются
        end
      end
    elseif op == "createType" or op == "createOperation" or op == "co" then
      local name = pipeVal(splitArgs(afterKeyword(node.text, op))[1])
      if name then
        if op == "createType" then
          if not isReservedFor(env, "type", name) then
            env.types[name] = { body = node.body, fields = collectTypeFields(node.body) }
          end
        else
          if not isReservedFor(env, "op", name) then
            env.ops[name] = node.body
          end
        end
      end
    elseif minus.endCommands[op] then
      -- команда хоста с телом: полностью отдаётся hook
      if minus.hook then minus.hook(node.text, node) end
    end
    return
  end

  -- обычная команда
  local text = node.text
  local head = (firstWord(text) or ""):match("^([^>]+)") or ""
  I.currentCmd = head

  if head == "cv" then
    local rest = afterKeyword(text, "cv")
    local nameTok, r = nextTokStr(rest)
    local name = pipeVal(nameTok)
    if name then
      r = trim(r or "")
      local v = VOID
      local expr = ""
      if r:sub(1, 1) == "=" then expr = trim(r:sub(2)) end
      if expr ~= "" then
        v = evalExprStr(env, ctx, expr)
        -- создание экземпляра типа: cv |x| = typename ...;
        local toks = tokenizeExpr(expr)
        local w1 = toks[1]
        if w1 and w1.k == "word" and (env.types[w1.s] or hostTypes[w1.s]) then
          local args = {}
          for i2 = 2, #toks do
            if toks[i2].k == "val" then
              local vv = getVar(env, ctx, toks[i2].s)
              args[#args+1] = (vv ~= nil) and vv or parseLiteral(toks[i2].s)
            end
          end
          local inst = instantiateType(env, ctx, w1.s, args)
          if inst then v = inst end
        end
      end
      declareVar(env, ctx, name, v)
    end
  elseif head == "set" then
    local target, expr = text:match("^set>v|([^|]+)|%s*=%s*(.*)$")
    if target and expr ~= nil then
      setVar(env, ctx, target, evalExprStr(env, ctx, expr))
    end
  elseif head == "variable.get" then
    local dest = text:match("^variable.get>v|([^|]+)|")
    local ws = splitArgs(afterKeyword(text, "variable.get"))
    local src = pipeVal(ws[2])
    if dest and src then
      local v = getVar(env, ctx, src)
      declareVar(env, ctx, dest, (v ~= nil) and v or VOID)
    end
  elseif head == "variable.control" then
    local ws = splitArgs(afterKeyword(text, "variable.control"))
    local orig, twin = pipeVal(ws[1]), pipeVal(ws[2])
    if orig and twin and orig ~= "b" and not orig:find("%.") then
      env.twins[twin] = resolveTwin(env, orig)
    end
  elseif head == "ct" then
    local rest = afterKeyword(text, "ct")
    local nameTok, r = nextTokStr(rest)
    local name = pipeVal(nameTok)
    if name and r and trim(r):sub(1, 1) == "=" then
      local list = {}
      local items = splitArgs(trim(r):sub(2))
      for _, it in ipairs(items) do
        local pv = pipeVal(it)
        if pv then
          local v = getVar(env, ctx, pv)
          list[#list+1] = (v ~= nil) and v or parseLiteral(pv)
        end
      end
      declareTable(env, ctx, name, list)
    end
  elseif head == "table.add" then
    local kind, name = text:match("^table.add>(%w+)|([^|]+)|")
    local rest = text:match("^table.add>%w+|[^|]+|%s*(.+)$")
    if kind and name and rest then
      local v = evalExprStr(env, ctx, rest)
      if kind == "vt" then
        local keyV = v
        -- table.add>vt|m| |key| |value| — два аргумента
        local ws = splitArgs(rest)
        if #ws >= 2 then
          local key = pipeVal(ws[1]) or valToStr(evalExprStr(env, ctx, ws[1]))
          local val = evalExprStr(env, ctx, table.concat(ws, " ", 2))
          local cur = getVar(env, ctx, name)
          if cur and cur.t == "vt" then cur.v[key] = val end
          return
        end
        local cur = getVar(env, ctx, name)
        if cur and cur.t == "vt" and keyV then cur.v[valToStr(keyV)] = VBool(true) end
        return
      end
      local list = getTable(env, ctx, name)
      if list then list[#list+1] = v end
    end
  elseif head == "table.del" then
    local ws = splitArgs(afterKeyword(text, "table.del"))
    local name, idxT = pipeVal(ws[1]), ws[2]
    local list = name and getTable(env, ctx, name)
    local idx = idxT and tonumber_str(valToStr(evalSingle(env, ctx, idxT)))
    if list and idx then table.remove(list, idx) end
  elseif head == "table.free" then
    local ws = splitArgs(afterKeyword(text, "table.free"))
    local name, idxT = pipeVal(ws[1]), ws[2]
    local list = name and getTable(env, ctx, name)
    local idx = idxT and tonumber_str(valToStr(evalSingle(env, ctx, idxT)))
    if list and idx and list[idx] ~= nil then list[idx] = VOID end
  elseif head == "table.compress" then
    local ws = splitArgs(afterKeyword(text, "table.compress"))
    local name = pipeVal(ws[1])
    local list = name and getTable(env, ctx, name)
    if list then
      local out = {}
      for _, e in ipairs(list) do
        if not (e and e.t == "void") then out[#out+1] = e end
      end
      for i = 1, #list do list[i] = nil end
      for i, e in ipairs(out) do list[i] = e end
    end
  elseif head == "table.get" then
    local dest = text:match("^table.get>tab|([^|]+)|")
    local ws = splitArgs(afterKeyword(text, "table.get"))
    local src = pipeVal(ws[2])
    if dest and src then
      local list = getTable(env, ctx, src)
      if list then
        local copy = copyList(list)
        local blk, key = dest:match("^(%w+)%.(%w+)$")
        if blk then
          local B = getBlockData(env, blk)
          if B then B.tabs[key] = copy end
        else
          env.tabs[dest] = copy
        end
      end
    end
  elseif head == "tab" or head == "tl" or head == "fl" or head == "vl" or head == "bl" then
    -- чтение как команда: безадресное, ничего не делает
  elseif head == "cf" then
    -- cf без тела (штатно обрабатывается как blk); сюда не попадает
  elseif head == "fft" then
    local ws = splitArgs(afterKeyword(text, "fft"))
    local name = pipeVal(ws[1])
    local codeVar = ws[2] and ws[2]:match("^v|(.*)|$")
    if name and codeVar then
      local src = getVar(env, ctx, codeVar)
      local srctext = src and valToStr(src) or ""
      local errs2 = {}
      local cmds2 = splitCommands(srctext, 1, errs2)
      local body2 = buildAST(cmds2, 1, false, errs2)
      declareFunction(env, ctx, name, body2)
    end
  elseif head == "function.call" then
    local ws = splitArgs(afterKeyword(text, "function.call"))
    local name = pipeVal(ws[1])
    if name then
      local args = {}
      if ws[2] then args[1] = evalSingle(env, ctx, ws[2]) end
      callFunction(env, ctx, name, args)
    end
  elseif head == "function.get" then
    local dest = text:match("^function.get>v|([^|]+)|")
    local ws = splitArgs(afterKeyword(text, "function.get"))
    local name = pipeVal(ws[2])
    if dest and name then declareVar(env, ctx, dest, VFuncRef(name)) end
  elseif head == "write" then
    local rest = afterKeyword(text, "write")
    if rest ~= "" then
      local v = evalExprStr(env, ctx, rest)
      emit(valToStr(v))
    end
  elseif head == "get" then
    local target = text:match("^get>v|([^|]+)|")
    if target then
      local line = ioReader and ioReader() or io.read("l")
      if line == nil then declareVar(env, ctx, target, VOID)
      else declareVar(env, ctx, target, VText(line)) end
    end
  elseif head == "add" then
    local ws = splitArgs(afterKeyword(text, "add"))
    local lname = pipeVal(ws[1])
    local flag = pipeVal(ws[2])
    if lname then loadLibrary(env, ctx, lname, flag == "true") end
  elseif head == "delete" then
    local ws = splitArgs(afterKeyword(text, "delete"))
    local kind, name = (ws[1] or ""):match("^(%w+)|(.*)|$")
    if kind == "vl" then
      if name ~= "b" and not BUILTIN[name] then
        name = resolveTwin(env, name)
        for tw, o in pairs(env.twins) do
          if o == name then env.twins[tw] = nil end
        end
        env.vars[name] = nil
        if ctx and ctx.locals then ctx.locals[name] = nil end
      end
    elseif kind == "tl" then env.tabs[name] = nil
    elseif kind == "fl" then env.funcs[name] = nil
    elseif kind == "bl" then
      -- bl|b| — базовая сущность: молча игнорируется
      if name ~= "b" then env.blocks[name] = nil end
    end
  elseif head == "return" then
    if ctx and (ctx.func or ctx.op) then
      local rest = afterKeyword(text, "return")
      local v = rest ~= "" and evalExprStr(env, ctx, rest) or VOID
      I.signal = { type = "return", value = v }
    end
    -- return вне функции: молча игнорируется
  elseif head == "stop" then
    local ws = splitArgs(afterKeyword(text, "stop"))
    local n = ws[1] and tonumber_str(valToStr(evalSingle(env, ctx, ws[1]))) or 1
    I.stopCount = I.stopCount + (n or 1)
  elseif head == "skip" then
    local ws = splitArgs(afterKeyword(text, "skip"))
    local n = ws[1] and tonumber_str(valToStr(evalSingle(env, ctx, ws[1]))) or 1
    I.skipCount = I.skipCount + (n or 1)
  elseif head == "stopProgram" then
    local rest = afterKeyword(text, "stopProgram")
    local v = rest ~= "" and evalExprStr(env, ctx, rest) or VOID
    I.signal = { type = "stop", value = v }
  else
    -- прямой вызов функции по имени: greet |a| |b|;
    -- один аргумент -> arg и arg1, несколько -> arg1..argN
    -- (поиск также в изолированных библиотеках: вызов разрешён)
    local fenv = env
    if not env.funcs[head] then
      for _, lenv in pairs(I.libs) do
        if lenv.funcs[head] then fenv = lenv; break end
      end
    end
    if fenv.funcs[head] then
      local args = {}
      local rest = afterKeyword(text, head)
      if rest ~= "" then
        for _, w in ipairs(splitArgs(rest)) do
          local pv = pipeVal(w)
          if pv then
            local v = getVar(env, ctx, pv)
            args[#args+1] = (v ~= nil) and v or parseLiteral(pv)
          end
        end
      end
      callFunction(fenv, ctx, head, args)
    end
    -- иначе — закон несуществующей команды: уже отдана hook
  end

  -- распространение skip/stop вверх (циклы смотрят и вычитают)
end

function execNodes(nodes, env, ctx)
  for _, node in ipairs(nodes) do
    execNode(node, env, ctx)
    if I.signal then return true end
    if I.skipCount > 0 or I.stopCount > 0 then return true end
  end
  return false
end

-- ===========================================================================
-- Библиотеки
-- ===========================================================================

local function readFile(p)
  local f = io.open(p, "r")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

function loadLibrary(env, ctx, name, isGlobal)
  local base = minus.baseDir or ""
  local src = libLoader and libLoader(name)
  if not src then
    src = readFile(base .. name .. ".minus")
       or readFile(base .. name .. ".mlib")
       or readFile(name .. ".minus")
       or readFile(name .. ".mlib")
  end
  if not src then return end
  local kind, lname, body, line0 = extractProgram(src)
  if not body then return end
  local errs = {}
  local cmds = splitCommands(body, line0 or 1, errs)
  local ast = buildAST(cmds, 1, false, errs)
  if isGlobal then
    local nctx = { libName = lname, locals = {} }
    execNodes(ast, env, nctx)
  else
    local lenv = newEnv(lname, "LIBRARY")
    local nctx = { libName = lname, locals = {} }
    execNodes(ast, lenv, nctx)
    I.libs[lname] = lenv
  end
end

-- ===========================================================================
-- Строковые утилиты, объявленные после использования (Lua upvalue-хаки)
-- ===========================================================================

function nextTokStr(s)
  s = trim(s or "")
  if s:sub(1, 1) == "|" then
    local e = s:find("|", 2, true)
    if not e then return s, "" end
    return s:sub(1, e), trim(s:sub(e + 1))
  end
  local w = s:match("^%S+")
  if not w then return "", "" end
  return w, trim(s:sub(#w + 1))
end

-- ===========================================================================
-- Проверки minus.errors (синтаксис и вложенность, без выполнения)
-- ===========================================================================

function minus.errors(src)
  local errs = {}
  local kind, name, body = extractProgram(src)
  if kind == "unterminated" then
    errs[#errs+1] = { line = 1, message = "_MINUS не закрыт _END_" }
    return errs
  end
  if not body then body = src end
  local cmds = splitCommands(body, 1, errs)

  -- незакрытые пайпы внутри команд
  for _, c in ipairs(cmds) do
    local text = c.text
    local inPipe = false
    for i = 1, #text do
      local ch = text:sub(i, i)
      if ch == "|" then inPipe = not inPipe end
    end
    if inPipe then
      errs[#errs+1] = { line = c.line, message = "незакрытый пайп | в команде" }
    end
  end

  local ast = buildAST(cmds, 1, false, errs)

  local function nameOf(head, text)
    local after = afterKeyword(text, head)
    return pipeVal((splitArgs(after))[1])
  end

  local function walk(nodes, inFunc, inBlock, depth)
    for _, node in ipairs(nodes) do
      if node.kind == "cmd" then
        local head = firstWord(node.text) or ""
        if head == "cv" or head == "ct" then
          local nm = nameOf(head, node.text)
          if nm == "b" then
            errs[#errs+1] = { line = node.line, message =
              "нельзя создать базовую сущность: " .. head .. " |b|" }
          elseif BUILTIN[nm] then
            errs[#errs+1] = { line = node.line, message =
              "переопределение встроенной команды: " .. nm }
          elseif minus.commands[nm] then
            errs[#errs+1] = { line = node.line, message =
              "имя зарезервировано хостом: " .. nm }
          end
        elseif head == "cf" then
          -- cf на верхнем уровне не бывает cmd-узлом (только blk)
        elseif head == "return" and not inFunc then
          errs[#errs+1] = { line = node.line, message = "return только в функциях" }
        elseif head == "delete" then
          local kind2, nm = (splitArgs(node.text)[2] or ""):match("^(%w+)|(.*)|$")
          if kind2 == "bl" and nm == "b" then
            errs[#errs+1] = { line = node.line, message =
              "базовая сущность не удаляется: delete bl|b|" }
          end
        end
      else
        local op = node.op
        if op == "block" then
          local nm = nameOf("block", node.text)
          if inBlock then
            errs[#errs+1] = { line = node.line, message = "блоки не вкладываются" }
          end
          if nm == "b" then
            errs[#errs+1] = { line = node.line, message = "нельзя создать блок b: он существует" }
          elseif minus.blocks[nm] then
            errs[#errs+1] = { line = node.line, message =
              "имя блока зарезервировано хостом: " .. nm }
          end
          if not (inBlock or false) then
            walk(node.body, inFunc, true, depth + 1)
          end
        elseif op == "cf" then
          local nm = nameOf("cf", node.text)
          if BUILTIN[nm] then
            errs[#errs+1] = { line = node.line, message =
              "переопределение встроенной команды: " .. nm }
          elseif minus.functions[nm] then
            errs[#errs+1] = { line = node.line, message =
              "имя функции зарезервировано хостом: " .. nm }
          end
          walk(node.body, true, inBlock, depth + 1)
        elseif op == "createType" then
          local nm = nameOf("createType", node.text)
          if minus.types[nm] then
            errs[#errs+1] = { line = node.line, message =
              "имя типа зарезервировано хостом: " .. nm }
          end
          walk(node.body, true, inBlock, depth + 1)
        elseif op == "co" or op == "createOperation" then
          local nm = nameOf(op, node.text)
          if minus.operations[nm] then
            errs[#errs+1] = { line = node.line, message =
              "имя операции зарезервировано хостом: " .. nm }
          end
          walk(node.body, true, inBlock, depth + 1)
        else
          walk(node.body, inFunc, inBlock, depth + 1)
          if node.els then walk(node.els, inFunc, inBlock, depth + 1) end
        end
      end
    end
  end
  walk(ast, false, false, 0)
  return errs
end

-- ===========================================================================
-- Запуск
-- ===========================================================================

function minus.setInfinityLimit(n)
  minus.infinityLimit = n
end

function minus.set(code)
  minus._stored = code
end

function minus.start(code)
  local src = code or minus._stored
  if not src then return nil end
  resetState()
  local kind, name, body, line0 = extractProgram(src)
  if kind == "unterminated" then
    return { error = "_MINUS не закрыт _END_" }
  end
  if not body then body = src; name = "program" end
  local errs = {}
  local cmds = splitCommands(body, line0 or 1, errs)
  local ast = buildAST(cmds, 1, false, errs)
  I.env = newEnv(name or "program", (kind == "LIBRARY") and "LIBRARY" or "PROGRAM")
  local ok, res = pcall(execNodes, ast, I.env, { libName = name, locals = {} })
  local stopValue = nil
  if not ok then
    return { name = name, output = table.concat(I.out), error = tostring(res), errors = errs }
  end
  if I.signal and I.signal.type == "stop" then
    stopValue = I.signal.value or VOID
    emit(valToStr(stopValue))
  end
  I.signal = nil
  if I.stopCount > 0 then I.stopCount = 0 end
  return { name = name, output = table.concat(I.out),
           stopValue = stopValue, errors = errs }
end

-- minus.link — расшифровка ссылок (доступ хоста только к чтению)
function minus.link(ref)
  local env = I.env or newEnv("program", "PROGRAM")
  local function copyListRO(list)
    local out = {}
    for i = 1, #list do
      local e = list[i]
      if e and (e.t == "table" or e.t == "vt") then out[i] = minus.link(e)
      else out[i] = e end
    end
    return out
  end
  if type(ref) == "string" then
    local name = resolveTwin(env, ref)
    if env.vars[name] then return minus.link(env.vars[name]) end
    if env.tabs[name] then return copyListRO(env.tabs[name]) end
    if env.blocks[name] then
      local bv, bt = {}, {}
      for k, v in pairs(env.blocks[name].vars) do bv[k] = v end
      for k, t in pairs(env.blocks[name].tabs) do bt[k] = copyListRO(t) end
      return { vars = bv, tabs = bt }
    end
    return nil
  end
  if type(ref) ~= "table" then return nil end
  if ref.t == "tl" then
    local list = env.tabs[ref.v]
    return list and copyListRO(list) or nil
  end
  if ref.t == "bl" then return minus.link(ref.v) end
  if ref.t == "fl" then
    local f = env.funcs[ref.v]
    return f and { name = ref.v, declBlock = f.declBlock } or nil
  end
  if ref.t == "table" then return copyListRO(ref.v) end
  if ref.t == "vt" then
    local out = {}
    for k, v in pairs(ref.v) do
      if v and (v.t == "table" or v.t == "vt") then out[k] = minus.link(v)
      else out[k] = v end
    end
    return out
  end
  if ref.t == "void" then return nil end
  return ref.v -- text/number/bool/symbol — исходное значение Lua
end

-- перехват вывода для тестов/встраивания
function minus.setWriter(fn)
  _G._minusWriter = fn
end

-- ===========================================================================
-- CLI
-- ===========================================================================

if arg and arg[0] and arg[0]:match("minus%.lua$") and arg[1] then
  local f = io.open(arg[1], "r")
  if not f then
    io.stderr:write("minus: файл не найден: " .. arg[1] .. "\n")
    os.exit(1)
  end
  local src = f:read("a")
  f:close()
  minus.baseDir = arg[1]:match("(.-)[^/\\]+$") or ""
  local res = minus.start(src)
  if res and res.error then
    io.stderr:write("minus: ошибка: " .. res.error .. "\n")
  end
end

return minus
