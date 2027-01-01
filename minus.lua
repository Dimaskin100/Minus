#!/usr/bin/env lua
-- minus.lua — интерпретатор Minus 5.0 (ядро; только код, без io/os)
-- Встраивание: local minus = dofile("minus.lua")
-- Исполнение MNS-файлов: runner.lua (программа-хост) или лаунчер ./minus

local minus = {}

local I = { namedSrc = {}, libSrc = {} }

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
minus.ignoreMarker = {} -- команды, в которых #_pipe_#/#_semi_# не заменяются
minus._manual = false   -- режим контроля: каждая команда сначала проходит hook
minus.infinityLimit = nil -- лимит итераций inf; nil — бесконечно (вердикт владельца)
minus.baseDir   = ""
-- Event-driven API (вердикт владельца, ит. 40): хуки объявляет хост, ядро
-- только вызывает их. Один колбэк minus(cmd, args, body) -> status, result,
-- cmd = {блок|nil, команда, ссылка_возврата}; write/get/add — тоже команды
-- хосту: write получает готовые строки (void -> пробел), get возвращает строку
-- (nil — void), add возвращает код библиотеки. Нет хука или отказ — молча
-- (вывод теряется, get — void): ядро чистое от io.
--   minusType(type, arg) -> map; type = {блок|nil, имя_типа}
--   minusOperator(req) -> значение
--                          req.operator = {блок|nil, имя_операции},
--                          req.args = {one, two} — значения хоста (ит. 42)
--   minus.call(имя, ...) -> значение хука; нет функции — nil, "hook 'имя' not found"
--
-- Хук неизвестных команд (вердикт владельца): программа объявляет cf |unknown|,
-- ядро вызывает unknown(имя, арг1, ...) после Lua-колбэка; проверка существования
-- обязательна. Возврат хука — результат команды (void — прежний закон: молча).
-- Типы: форма имя|param|^|arg| (и ^v|перем|); цепочка из ^ не продолжается —
-- максимум два слота, лишнее отбрасывается; блоки — тот же закон (блок.тип|...|).
-- Слоты в теле cty: "param" — первый (до ^, прописан программистом, кодом
-- не изменяется), "arg" — второй/аргумент (после ^); других имён и
-- таблицы tb|arg|^|i| в типах нет (вердикт владельца).
minus.onHost        = nil
minus.minusType     = nil
minus.minusOperator = nil

-- колбэки хоста: поле модуля или глобальная функция:
-- function minus(cmd, args, body), function minusType(type, arg),
-- function minusOperator(req); req.operator = {блок, имя}, req.args = {one, two}
local function getHostCb()
  if type(minus.onHost) == "function" then return minus.onHost end
  local g = _G.minus
  if type(g) == "function" then return g end
  return nil
end

local function getMinusTypeFn()
  if type(minus.minusType) == "function" then return minus.minusType end
  if type(_G.minusType) == "function" then return _G.minusType end
  return nil
end

local function getMinusOpFn()
  if type(minus.minusOperator) == "function" then return minus.minusOperator end
  if type(_G.minusOperator) == "function" then return _G.minusOperator end
  return nil
end

-- ===========================================================================
-- Базовые сущности и встроенные команды
-- ===========================================================================

local BUILTIN = {}
for _, c in ipairs({
  "cv","set","ct","tl","fl","vl","bl","cf","fft","bn","b",
  "write","get","if","else","end","for","inf","skip","stop","stopProgram",
  "block","control","createType","cty","co","createOperation","add","delete",
  "return","function.call","function.get","variable.get","variable.control",
  "table.add","table.del","table.delete","table.free","table.compress","table.get",
  "vn","tn","fn","tyn","on","void","true","false","transform",
  "tableToText","textToTable","table.control","type","toshare","len",
}) do BUILTIN[c] = true end

-- ===========================================================================
-- Значения
--   типы: text, number, bool, symbol, void; ссылки: vl/tl/fl/bl;
--   table (копия списка); inst — экземпляр cty (поля во внутреннем контейнере)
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
local function VInst(map, tn) return { t = "inst", v = map, tn = tn } end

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
-- маркеры #_pipe_#/#_semi_# заменяются здесь (кроме minus.ignoreMarker);
-- при замене склеиваются со словами: |A #_pipe_# B| -> A|B
-- Minus-значение -> значение хоста (ит. 42): text = string, number = number,
-- bool = bool, symbol = char (строка из одного символа), void = nil,
-- таблица = список, экземпляр = словарь полей
local function toHost(v)
  if v == nil or v.t == "void" then return nil end
  if v.t == "table" then
    local out = {}
    for i = 1, #v.v do out[i] = toHost(v.v[i]) end
    return out
  end
  if v.t == "inst" then
    local out = {}
    for k, e in pairs(v.v) do out[k] = toHost(e) end
    return out
  end
  return v.v
end

local function parseLiteral(s)
  local slit = s:match("^minus|(.*)|$")
  if slit then return VText(slit) end -- системный литерал safeArgument
  if s == "?" then return VOID end -- литерал void
  if not (I.currentCmd and minus.ignoreMarker[I.currentCmd]) then
    s = s:gsub(" #_pipe_# ", "|"):gsub(" #pipe# ", "|")
    s = s:gsub(" #_semi_# ", ";"):gsub(" #semi# ", ";")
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
    local maxI = tabMax(v.v)
    for i = 1, maxI do
      local e = v.v[i]
      if e == nil then parts[#parts+1] = "()" -- дыра от table.del
      elseif e.t == "void" then parts[#parts+1] = "void"
      else parts[#parts+1] = valToStr(e) end
    end
    return "{" .. table.concat(parts, " ") .. "}"
  end
  if t == "inst" then
    return v.tn or "inst" -- поля экземпляра снаружи не видны: только имя типа
  end
  if t == "tl" then return "tl|" .. v.v .. "|" end
  if t == "fl" then return "fl|" .. v.v .. "|" end
  if t == "bl" then return "bl|" .. v.v .. "|" end
  return tostring(v.v)
end

-- верхний индекс таблицы с учётом дыр (nil посреди массива)
tabMax = function(list)
  local maxI = #list
  for k in pairs(list) do
    if type(k) == "number" and k > maxI then maxI = k end
  end
  return maxI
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

local function tstrip(str)
  return (str:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function escTrans(str)
  return (str:gsub("|", " #_pipe_# "):gsub(";", " #_semi_# "))
end

local function unescTrans(str)
  return (str:gsub(" #_pipe_# ", "|"):gsub(" #_semi_# ", ";")
             :gsub("#_pipe_#", "|"):gsub("#_semi_#", ";"))
end

local function serializeVal(v)
  local t = v and v.t or "void"
  -- формат таблиц (вердикт владельца): number|0|, text| |, bool|false|,
  -- symbol| |, void; дыра — void; вложенность запрещена (таблица -> void)
  if t == "number" then return "number|" .. numToStr(v.v) .. "|"
  elseif t == "bool" then return "bool|" .. tostring(v.v) .. "|"
  elseif t == "symbol" then return "symbol|" .. escTrans(valToStr(v)) .. "|"
  elseif t == "text" then return "text|" .. escTrans(valToStr(v)) .. "|"
  else return "void" end
end

function serializeList(list)
  if not list then return "" end
  local parts = {}
  local maxI = #list
  for k in pairs(list) do
    if type(k) == "number" and k > maxI then maxI = k end
  end
  for i = 1, maxI do
    parts[#parts+1] = serializeVal(list[i]) -- дыра и void в транспорте неразличимы
  end
  return table.concat(parts, ", ")
end

local function splitTransport(str)
  local items, cur, depth = {}, {}, 0
  for i = 1, #str do
    local c = str:sub(i, i)
    if c == "|" then
      depth = (depth == 0) and 1 or 0
      cur[#cur+1] = c
    elseif c == "," and depth == 0 then
      local item = tstrip(table.concat(cur))
      if item ~= "" then items[#items+1] = item end
      cur = {}
    else
      cur[#cur+1] = c
    end
  end
  local item = tstrip(table.concat(cur))
  if item ~= "" then items[#items+1] = item end
  return items
end

-- автопарсер (вердикт владельца): распознавание — маркер minusTable в начале
-- и завершающий ; ; дыра и void в транспорте неразличимы, вложенность запрещена
local function isMinusTable(str)
  if type(str) ~= "string" then return false end
  local t = tstrip(str)
  return t:match("^minusTable%s") ~= nil and t:match(";%s*$") ~= nil
end

local function parseTransport(str)
  local list = {}
  local idx = 0
  local body = str:match("^minusTable%s+(.*)$") or str
  body = body:gsub("%s*;%s*$", "")
  for _, item in ipairs(splitTransport(body)) do
    local kind, val = item:match("^(%a+)|(.*)|$")
    idx = idx + 1
    if kind == "number" then
      list[idx] = VNum(tonumber(val) or 0)
    elseif kind == "bool" then
      list[idx] = VBool(val == "true")
    elseif kind == "symbol" then
      list[idx] = VSym(unescTrans(val))
    elseif kind == "text" then
      list[idx] = VText(unescTrans(val))
    else
      list[idx] = VOID -- void (в т.ч. дыра) и всё нераспознанное
    end
  end
  return list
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
        -- свой _END_ модуля: строка, завершённая переводом строки, иначе конец исходника
        -- (%s*$ один не годится: в много-модульном файле он находит последний _END_)
        local send = src:find("\n_END_%s*\n", eol) or src:find("\n_END_%s*$", eol)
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
          local sendEol = src:find("\n", send + 1, true) or (#src + 1)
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
  local inComment = false
  for i = 1, #body do
    local c = body:sub(i, i)
    if c == "\n" then line = line + 1 end
    if inComment then
      if c == ";" and not inPipe then inComment = false; buf = {}; startLine = line end
    elseif c == "|" then
      inPipe = not inPipe
      buf[#buf+1] = c
    elseif c == ";" and not inPipe then
      cmds[#cmds+1] = { text = trim(table.concat(buf)), line = startLine }
      buf = {}
      startLine = line
    elseif c == "!" and not inPipe and trim(table.concat(buf)) == "" then
      inComment = true -- комментарий ! текст; до первой ;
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
  text = text:gsub(" #_pipe_# ", "|"):gsub(" #pipe# ", "|")
  text = text:gsub(" #_semi_# ", ";"):gsub(" #semi# ", ";")
  return text
end

-- разбор на слова с сохранением пайп-групп (|текст с пробелами|);
-- запятая вне пайпов — разделитель аргументов (канон Build 2)
local function splitArgs(text)
  local ws, cur, inPipe = {}, {}, false
  local function push()
    if #cur > 0 then
      local tok = table.concat(cur)
      -- safeArgument: токены белого списка хоста защищаются системным литералом
      if minus._safeArgs and minus._safeArgs[tok] then
        tok = "minus|" .. tok .. "|"
      end
      ws[#ws+1] = tok
      cur = {}
    end
  end
  for i = 1, #text do
    local c = text:sub(i, i)
    if c == "|" then
      inPipe = not inPipe
      cur[#cur+1] = c
    elseif not inPipe and (c:match("%s") or c == ",") then
      push()
    else
      cur[#cur+1] = c
    end
  end
  push()
  return ws
end

local OPENERS = {
  ["if"] = true, ["for"] = true, inf = true, cf = true, block = true,
  createType = true, cty = true, co = true, createOperation = true,
}

local function isOpen(head)
  return OPENERS[head] or minus.endCommands[head] ~= nil
end

local function firstWord(text)
  return text:match("^([^%s|]+)")
end

-- голова команды без ссылки возврата (cmd>v|x| -> cmd) и префикса l.
local function cmdHeadName(text)
  local h = firstWord(text) or ""
  h = h:match("^(.-)>") or h
  return h:match("^l%.(%w+)$") or h
end

-- сборка тела блока из очереди: до парного end; на глубине 1;
-- else; на глубине 1 делит тело на две ветки (только для if)
local function collectUntil(cmds, pos, allowElse)
  local body = {}
  local els = nil
  local cur = body
  local depth = 0
  while pos <= #cmds do
    local c = cmds[pos]
    local head = cmdHeadName(c.text)
    if depth == 0 and head == "end" then
      return body, els, pos + 1, true
    elseif depth == 0 and allowElse and head == "else" then
      els = {}
      cur = els
    else
      if OPENERS[head] or minus.endCommands[head] then
        depth = depth + 1
      elseif head == "end" then
        depth = depth - 1
      end
      cur[#cur+1] = c
    end
    pos = pos + 1
  end
  return body, els, pos, false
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
  I.libCache = {}
  I.depth = 0
  I.namedSrc = {}
  I.libSrc = {}
end

-- вывод: хук писателя (тесты/встраивание) либо stdout + capture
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
  local blk, key = name:match("^(.-)%.(.+)$")
  if blk then
    if blk == "b" then blk = ctx and ctx.declBlock end -- b. — самоссылка блока
    local B = blk and getBlockData(env, blk)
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
  local v = env.vars[name]
  if v ~= nil then return v end
  -- контекстные переменные (канон Т-5): читаются и голым токеном, и через ссылку;
  -- глобальное/локальное создание затеняет контекстное
  if name == "name" then return VText((ctx and ctx.libName) or env.name) end
  if name == "fn" then return (ctx and ctx.func) and VText(ctx.func) or VOID end
  if name == "vn" then return (ctx and ctx.vn) and VText(ctx.vn) or VOID end
  if name == "tn" then return (ctx and ctx.tn) and VText(ctx.tn) or VOID end
  if name == "bn" then return (ctx and ctx.declBlock) and VText(ctx.declBlock) or VOID end
  if name == "tyn" then return (ctx and ctx.typ) and VText(ctx.typ) or VOID end
  if name == "on" then return (ctx and ctx.op) and VText(ctx.op) or VOID end
  return nil
end

-- резерв хоста minus.commands/types/operations — массивы строк
local function hostHas(list, name)
  if type(list) ~= "table" then return false end
  for _, v in ipairs(list) do
    if v == name then return true end
  end
  return false
end

local function isReservedFor(env, kind, name)
  if name == "b" then return true end -- базовая сущность существует
  -- структурные резервы: адрес l. занят локальностью, local — её полное имя;
  -- остальные имена (в т.ч. встроенные команды) свободны: сущности разведены
  -- явными адресами (v|, tb|, cf|, cty|, bl|)
  if kind == "block" and (name == "l" or name == "local") then return true end
  if kind == "cmd" and hostHas(minus.commands, name) then return true end
  if kind == "tab" and minus.tables[name] then return true end
  if kind == "func" and minus.functions[name] then return true end
  if kind == "block" and minus.blocks[name] then return true end
  if kind == "type" and hostHas(minus.types, name) then return true end
  if kind == "op" and hostHas(minus.operations, name) then return true end
  -- символьные запреты имён (вердикт владельца): точка в имени блока ломает
  -- адресацию блок.имя; '>' в имени функции — приёмники вызова/возврата;
  -- '_' в имени операции — границы операторов _+_, _имя_
  if type(name) == "string" then
    if kind == "block" and name:find(".", 1, true) then return true end
    if kind == "func" and name:find(">", 1, true) then return true end
    if kind == "op" and name:find("_", 1, true) then return true end
  end
  return false
end

-- запись переменной; dotted имя пишет в блок
local function setVar(env, ctx, name, value)
  name = resolveTwin(env, name)
  if name == "param" and ctx and ctx.typ then return end -- param типа неизменяем кодом
  local blk, key = name:match("^(.-)%.(.+)$")
  if blk then
    if blk == "b" then blk = ctx and ctx.declBlock end
    local B = blk and getBlockData(env, blk)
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
  if name:match("^l%.") then
    -- канон локальности: l. внутри блока — поле блока, вне блока — несуществующее
    local lname = name:match("^l%.cv%s*(.+)$") or name:match("^l%.(.+)$")
    if lname then
      local lblk = ctx and (ctx.inBlockDecl or ctx.declBlock)
      local B = lblk and getBlockData(env, lblk)
      if B and B.vars[lname] == nil then B.vars[lname] = value
      elseif not B and ctx and (ctx.func or ctx.typ or ctx.op) then
        ctx.locals[lname] = value -- локаль вызова cf/co/cty (вердикт владельца)
      end
    end
    return
  end
  local blk, key = name:match("^(.-)%.(.+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B then
      if B.vars[key] == nil then B.vars[key] = value end -- переопределение запрещено
    end
    return
  end
  if ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B and B.vars[name] == nil then B.vars[name] = value end
    return
  end
  if ctx and ctx.instance then
    local cur = ctx.instance[name]
    if cur == nil or cur == VOID then ctx.instance[name] = value end
    return
  end
  -- cv в теле функции — глобал (тело функции — место исполнения, не рождения)
  if env.vars[name] == nil then env.vars[name] = value end -- сначала delete
end
local function declareTable(env, ctx, name, list)
  if isReservedFor(env, "tab", name) then return end
  if name:match("^l%.") then
    -- l.ct внутри блока — таблица блока; вне блока — несуществующее
    local lname = name:match("^l%.ct%s*(.+)$") or name:match("^l%.(.+)$")
    if lname then
      local lblk = ctx and (ctx.inBlockDecl or ctx.declBlock)
      local B = lblk and getBlockData(env, lblk)
      if B and B.tabs[lname] == nil then B.tabs[lname] = list end
    end
    return
  end
  local blk, key = name:match("^(.-)%.(.+)$")
  if blk then
    local B = getBlockData(env, blk)
    if B and B.tabs[key] == nil then B.tabs[key] = list end
    return
  end
  if ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B and B.tabs[name] == nil then B.tabs[name] = list end
    return
  end
  if env.tabs[name] == nil then env.tabs[name] = list end
end

local function getTable(env, ctx, name)
  if type(name) ~= "string" or name == "" then return nil end
  name = resolveTwin(env, name)
  local blk, key = name:match("^(.-)%.(.+)$")
  if blk then
    if blk == "b" then blk = ctx and ctx.declBlock end -- b. — самоссылка блока
    local B = blk and getBlockData(env, blk)
    if B and B.tabs[key] then return B.tabs[key] end
    return nil
  end
  if ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B and B.tabs[name] then return B.tabs[name] end
  end
  if ctx and ctx.localTabs and ctx.localTabs[name] then return ctx.localTabs[name] end
  return env.tabs[name]
end

-- ===========================================================================
-- Выражения
-- ===========================================================================

-- токенизация: {k="val"|"op"|"word", s=...};
-- операторы только в подчёркиваниях _имя_ (канон); голые & и % — инфикс
-- (аргументы условий); ^ — синтаксис индексации
local function tokenizeExpr(s)
  local toks, i, n = {}, 1, #s
  local inPipe, buf = false, nil
  local function flushBuf()
    if buf and #buf > 0 then
      toks[#toks+1] = { k = "word", s = table.concat(buf) }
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
    elseif c:match("%s") or c == "," then
      flushBuf()
    elseif c == "_" then
      flushBuf()
      local j = s:find("_", i + 1, true)
      if j and j > i + 1 then
        toks[#toks+1] = { k = "op", s = s:sub(i + 1, j - 1) }
        i = j
      else
        buf = buf or {}
        buf[#buf+1] = c
      end
    elseif c == "^" or c == "&" or c == "%" then
      flushBuf()
      toks[#toks+1] = { k = "op", s = c }
    else
      buf = buf or {}
      buf[#buf+1] = c
    end
    i = i + 1
  end
  if inPipe then toks[#toks+1] = { k = "unclosed" } end
  flushBuf()
  return toks
end

local callCustomOp -- форвард: определён в разделе функций

local function applyOp(env, ctx, op, a, b)
  if op == "+" then
    if a.t == "number" and b.t == "number" then return VNum(a.v + b.v) end
    -- void в арифметике = 0 (вердикт владельца): void _+_ 5 = 5;
    -- void в склейке = пробел (вердикт владельца): void _+_ t|abc| = " abc"
    local function num0(v)
      if v.t == "void" then return 0 end
      if v.t == "number" then return v.v end
      return tonumber_str(valToStr(v)) or tonumber(valToStr(v))
    end
    local na, nb = num0(a), num0(b)
    if na and nb then return VNum(na + nb) end
    local function s0(v)
      if v.t == "void" then return " " end
      return valToStr(v)
    end
    return VText(s0(a) .. s0(b))
  elseif op == "-" or op == "*" or op == "/" then
    local function toNum(v)
      if v.t == "void" then return 0 end -- void в арифметике = 0
      if v.t == "number" then return v.v end
      if v.t == "bool" then return v.v and 1 or 0 end
      local n = tonumber_str(valToStr(v)) or tonumber(valToStr(v))
      return n or 0
    end
    local x, y = toNum(a), toNum(b)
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
  elseif op == ">=" or op == "<=" then
    local function cmpVal2(v, other)
      v = transformVoid(v, other)
      if v.t == "number" then return v.v end
      local n = tonumber_str(valToStr(v)) or tonumber(valToStr(v))
      return n
    end
    local x, y = cmpVal2(a, b), cmpVal2(b, a)
    if x == nil or y == nil then
      local sa, sb = valToStr(transformVoid(a, b)), valToStr(transformVoid(b, a))
      if op == ">=" then return VBool(sa >= sb) else return VBool(sa <= sb) end
    end
    if op == ">=" then return VBool(x >= y) else return VBool(x <= y) end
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
  return callCustomOp(env, ctx, op, a, b)
end

-- чтение по термину-слову: tb/tl/fl/vl/bl, name.v|key|, name.tab|key|,
-- b./l., vn/tn/fn/bn/tyn/on, true/false/void, числа
local instantiateType -- форвард: определён в разделе типов

local function readWordTerm(env, ctx, word, toks, pos)
  local function peekVal()
    local t = toks[pos]
    if t and t.k == "val" then return t.s, pos + 1 end
    return nil, pos
  end
  if word == "function.call" then
    local nm, np = peekVal()
    if not nm and toks[pos] and toks[pos].k == "word" and toks[pos].s == "v"
       and toks[pos + 1] and toks[pos + 1].k == "val" then
      local fv = getVar(env, ctx, toks[pos + 1].s)
      nm = fv and ((fv.t == "fl" and fv.v) or valToStr(fv)) or toks[pos + 1].s
      np = pos + 2
    end
    if nm then
      local args, np2 = {}, np
      while toks[np2] do
        local t = toks[np2]
        if t.k == "val" then
          local av = getVar(env, ctx, t.s)
          args[#args+1] = (av ~= nil) and av or parseLiteral(t.s)
          np2 = np2 + 1
        elseif t.k == "word" and t.s == "v" and toks[np2 + 1]
               and toks[np2 + 1].k == "val" then
          local av = getVar(env, ctx, toks[np2 + 1].s)
          args[#args+1] = (av ~= nil) and av or parseLiteral(toks[np2 + 1].s)
          np2 = np2 + 2
        else break end
      end
      return callFunction(env, ctx, nm, args), np2
    end
    return VOID, pos
  end
  if word == "void" or word == "?" then return VOID, pos end
  if word == "true" then return VBool(true), pos end
  if word == "false" then return VBool(false), pos end
  if word == "l.name" then return VOID, pos end -- форма удалена (Т-5): закон void
  if word == "l.v" or word == "l.tb" then
    -- l. внутри блока — синоним b. (поля блока); вне блока — несуществующее -> void
    local key, np = peekVal()
    if not key then return VOID, pos end
    local lblk = ctx and (ctx.inBlockDecl or ctx.declBlock)
    local B = lblk and getBlockData(env, lblk)
    if B then
      if word == "l.v" then
        if B.vars[key] ~= nil then return B.vars[key], np end
      else
        if B.tabs[key] then return VTab(copyList(B.tabs[key])), np end
      end
    elseif word == "l.v" and ctx and (ctx.func or ctx.typ or ctx.op) then
      local lv = ctx.locals and ctx.locals[key]
      if lv ~= nil then return lv, np end -- локаль вызова cf/co/cty
    end
    return VOID, np
  end
  -- типизированные литералы (канон): t|...|, n|...|, b|...|, s|...| —
  -- одиночная буква + пайп-значение; невалидное содержимое -> void
  if (word == "t" or word == "n" or word == "b" or word == "s")
     and toks[pos] and toks[pos].k == "val" then
    local sv = toks[pos].s
    if word == "t" then return VText(sv), pos + 1 end
    if word == "n" then
      local num = tonumber_str(sv)
      return (num ~= nil) and VNum(num) or VOID, pos + 1
    end
    if word == "b" then
      if sv == "true" then return VBool(true), pos + 1 end
      if sv == "false" then return VBool(false), pos + 1 end
      return VOID, pos + 1
    end
    if utf8len(sv) == 1 then return VSym(sv), pos + 1 end -- s|x| — symbol
    return VOID, pos + 1
  end
  if word == "b" then
    if ctx and ctx.declBlock then return VBlkRef(ctx.declBlock), pos end
    return VOID, pos
  end
  if word == "v" or word == "variable" then
    local nm, np = peekVal()
    if nm then
      local v = getVar(env, ctx, nm)
      return (v ~= nil) and v or VOID, np
    end
    return VOID, pos
  end
  if env.types[word] or getMinusTypeFn() then
    local args, np = {}, pos
    while toks[np] and toks[np].k == "val" do
      local av = getVar(env, ctx, toks[np].s)
      args[#args+1] = (av ~= nil) and av or parseLiteral(toks[np].s)
      np = np + 1
    end
    -- двухслотовый вызов (вердикт владельца): имя|data|^|argument| и имя|data|^v|перем| —
    -- литеральный слот data + динамический слот argument, как индексация таблиц
    if toks[np] and toks[np].k == "op" and toks[np].s == "^" then
      local nt, np2 = toks[np + 1], np + 1
      if nt and nt.k == "val" then
        local av = getVar(env, ctx, nt.s)
        args[#args+1] = (av ~= nil) and av or parseLiteral(nt.s)
        np2 = np + 2
      elseif nt and nt.k == "word" and nt.s == "v" and toks[np + 2]
             and toks[np + 2].k == "val" then
        local av = getVar(env, ctx, toks[np + 2].s)
        args[#args+1] = (av ~= nil) and av or parseLiteral(toks[np + 2].s)
        np2 = np + 3
      end
      if np2 > np + 1 then np = np2 end -- неканоничный ^ не съедается: уйдёт в индексацию
    end
    local inst = instantiateType(env, ctx, word, args)
    if inst then return inst, np end
  end
  local prefix, suffix = word:match("^(.-)%.(v)$")
  if not prefix then prefix, suffix = word:match("^(.-)%.(tb)$") end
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
    -- поле экземпляра cty: value.v|key|
    if key then
      local base
      if prefix == "l" then base = nil
      else base = getVar(env, ctx, prefix) end
      if base and base.t == "inst" then
        local v = base.v[key]
        return (v ~= nil) and v or VOID, np
      end
    end
    return VOID, np
  end
  if word == "tb" or word == "tl" or word == "vl" or word == "fl" or word == "bl" then
    local nm, np = peekVal()
    if not nm then return VOID, pos end
    if word == "tb" then -- tb| — каноническая форма; tab| вычеркнут (вердикт владельца)
      local list = getTable(env, ctx, nm)
      local t2 = toks[np]
      if t2 and t2.k == "op" and t2.s == "^" then
        local nt = toks[np + 1]
        local idx, np2 = nil, np + 1
        if nt and nt.k == "val" then
          idx = tonumber_str(nt.s) or tonumber(nt.s); np2 = np + 2
        elseif nt and nt.k == "word" and nt.s == "v" and toks[np + 2]
               and toks[np + 2].k == "val" then
          local iv = getVar(env, ctx, toks[np + 2].s)
          idx = iv and tonumber_str(valToStr(iv)) or nil
          np2 = np + 3
        end
        if idx then
          local e = list and list[idx] or nil
          return (e ~= nil) and e or VOID, np2
        end
      end
      if list then return VNum(tabMax(list)), np end -- tb|имя| без индекса — длина
      return VNum(0), np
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
  local dn, dfn = word:match("^(.-)%.(.+)$")
  if dn == "function" then
    dfn = word:match("^function%.(.+)$"); dn = nil
  elseif dfn and (dfn == "v" or dfn == "tb" or dfn == "name") then
    dfn = nil -- блок.v|...|, блок.tb|...|, l.name — не вызовы
  end
  if dn and dfn and (env.types[dn .. "." .. dfn] or getMinusTypeFn()) then
    local args, np = {}, pos
    while toks[np] and toks[np].k == "val" do
      local av = getVar(env, ctx, toks[np].s)
      args[#args+1] = (av ~= nil) and av or parseLiteral(toks[np].s)
      np = np + 1
    end
    local inst = instantiateType(env, ctx, dn .. "." .. dfn, args)
    if inst then return inst, np end
  end
  if dfn then
    local args, np = {}, pos
    while toks[np] do
      local t = toks[np]
      if t.k == "val" then
        local av = getVar(env, ctx, t.s)
        args[#args+1] = (av ~= nil) and av or parseLiteral(t.s)
        np = np + 1
      elseif t.k == "word" and t.s == "v" and toks[np + 1]
             and toks[np + 1].k == "val" then
        local av = getVar(env, ctx, toks[np + 1].s)
        args[#args+1] = (av ~= nil) and av or parseLiteral(toks[np + 1].s)
        np = np + 2
      else break end
    end
    return callFunction(env, ctx, dfn, args), np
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
  end
  return VOID, pos + 1
end

local function parseExpr(env, ctx, toks, pos)
  local v, p = parseTerm(env, ctx, toks, pos)
  pos = p
  while true do
    local t = toks[pos]
    if not t or t.k ~= "op" then break end -- строго левая ассоциативность
    pos = pos + 1
    local rhs, np = parseTerm(env, ctx, toks, pos)
    pos = np
    if t.s == "^" then
      local idx = tonumber_str(valToStr(rhs))
      local e
      if v.t == "table" and idx then
        e = v.v[idx]
      elseif v.t == "tl" and idx then
        local list = getTable(env, ctx, v.v)
        e = list and list[idx] or nil
      end
      v = (e ~= nil) and e or VOID
    else
      v = applyOp(env, ctx, t.s, v, rhs)
    end
  end
  return v, pos
end

-- условие if: & и % — аргументы (И/ИЛИ), не операторы;
-- сплит по top-level &/% вне пайпов: % делит на ИЛИ-группы, & — И внутри
local evalExprStr -- форвард
local writeReceiver -- форвард
local function evalCondStr(env, ctx, s)

  local parts, cur, inPipe = { {} }, {}, false
  local i = 1
  while i <= #s do
    local three = s:sub(i, i + 2)
    if s:sub(i, i) == "|" then
      inPipe = not inPipe
      cur[#cur+1] = "|"
      i = i + 1
    elseif not inPipe and (three == " & " or three == " % ") then
      parts[#parts][#parts[#parts]+1] = table.concat(cur)
      cur = {}
      parts[#parts+1] = {}
      if three == " % " then parts[#parts].lor = true end
      i = i + 2
    else
      cur[#cur+1] = s:sub(i, i)
      i = i + 1
    end
  end
  parts[#parts][#parts[#parts]+1] = table.concat(cur)
  local result = nil
  for _, g in ipairs(parts) do
    local vand = true
    for _, e in ipairs(g) do
      local v = evalExprStr(env, ctx, e)
      if not truthy(v) then vand = false; break end
    end
    if g.lor then
      result = (result == true) or vand
    else
      result = vand
    end
  end
  return VBool(result == true)
end

function evalExprStr(env, ctx, s)
  local toks = tokenizeExpr(s or "")
  for _, t in ipairs(toks) do
    if t.k == "unclosed" then return VOID end
  end
  local v = parseExpr(env, ctx, toks, 1)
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
  if not body and ctx and ctx.declBlock then
    -- операция блока: сосед по лексической привязке (как b.фн, вердикт владельца)
    body = env.ops[ctx.declBlock .. "." .. name]
  end
  if body then
    I.depth = (I.depth or 0) + 1
    if I.depth > (minus.depthLimit or 5000) then
      I.depth = I.depth - 1
      return VOID -- превышение глубины: закон void
    end
    local nctx = { locals = { arg1 = a, arg2 = b }, op = name,
                   libName = ctx and ctx.libName, declBlock = ctx and ctx.declBlock,
                   localTabs = { arg = { a, b } } }
    runCmds(body, env, nctx)
    I.depth = I.depth - 1
    if I.signal and I.signal.type == "return" then
      local v = I.signal.value
      I.signal = nil
      return v or VOID
    end
    return VOID
  end
  local opfn = getMinusOpFn()
  if opfn then
    -- контракт хоста (вердикт владельца): operator = {блок, операция},
    -- args = {one, two}; значения Minus при передаче хосту — типы хоста (ит. 42)
    local qblk, qname = name:match("^(.-)%.(.+)$")
    local blk = qblk or (ctx and ctx.declBlock) or nil
    local ok, r = pcall(opfn, { operator = { blk, qname or name },
                                args = { toHost(a), toHost(b) } })
    if ok and r ~= nil then
      if type(r) == "table" and r.t then return r end
      if type(r) == "number" then return VNum(r) end
      if type(r) == "boolean" then return VBool(r) end
      if type(r) == "table" then return VInst(r, nil) end
      return VText(tostring(r))
    end
  end
  return VOID
end

function callFunction(env, ctx, name, args)
  local f = env.funcs[name]
  if not f then
    local blk, fn = name:match("^(.-)%.(.+)$")
    if blk == "b" then blk = ctx and ctx.declBlock end -- b.имя — свой блок
    local B = blk and env.blocks[blk]
    if B and B.funcs and B.funcs[fn] then f = B.funcs[fn] end
  end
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
  I.depth = (I.depth or 0) + 1
  if I.depth > (minus.depthLimit or 5000) then
    I.depth = I.depth - 1
    return VOID -- превышение глубины: закон void
  end
  local nctx = { locals = {}, func = name, declBlock = f.declBlock,
                 libName = f.lib }
  if args and #args > 0 then
    local alist = {}
    for i2, a in ipairs(args) do
      alist[i2] = a
      nctx.locals["arg" .. i2] = a
    end
    if #args == 1 then nctx.locals["arg"] = args[1] end
    nctx.localTabs = { arg = alist } -- tab|arg|^|1|, ^|2|... (канон)
  end
  runCmds(f.body, fenv, nctx)
  I.depth = I.depth - 1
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
  for _, c in ipairs(body or {}) do
    local t = c.text:gsub("^l%.", "")
    local f = t:match("^cv%s+|([^|]+)|")
    if f then fields[#fields+1] = f end
  end
  return fields
end

-- V-значение из Lua-значения (для полей типов от хоста)
local function vFromLua(x, tn)
  if type(x) == "number" then return VNum(x) end
  if type(x) == "boolean" then return VBool(x) end
  if type(x) == "string" then return VText(x) end
  if type(x) == "table" and x.t then return x end
  if type(x) == "table" then
    local m = {}
    for k, v in pairs(x) do m[k] = vFromLua(v, tn) end
    return VInst(m, tn)
  end
  return VOID
end

instantiateType = function(env, ctx, name, args)
  if args and #args > 2 then args = { args[1], args[2] } end -- максимум два слота (вердикт владельца)
  local def = env.types[name]
  if def then
    local map = {}
    for _, f in ipairs(def.fields) do map[f] = VOID end
    local nctx = { locals = {}, instance = map, typ = name,
                   libName = ctx and ctx.libName, declBlock = ctx and ctx.declBlock,
                   vn = ctx and ctx.vn or nil }
    if args and #args > 0 then
      nctx.locals["param"] = args[1] -- параметр: первый слот, до ^ (вердикт владельца)
      nctx.locals["arg"] = args[2] or VOID -- аргумент: второй слот, после ^
    end
    runCmds(def.body, env, nctx)
    if I.signal and I.signal.type == "return" then
      local v = I.signal.value
      I.signal = nil
      if v and v.t == "bool" and v.v == true then
        return VInst(map, name) -- return |true|; — маркер завершения: поля в экземпляре
      end
      return v or VOID -- cty возвращает любое вычисленное значение
    end
    I.signal = nil
    return VInst(map, name)
  end
  local tfn = getMinusTypeFn()
  if tfn then
    local blk, nm = name:match("^(.-)%.(.+)$")
    local hargs = {}
    for _, av in ipairs(args or {}) do hargs[#hargs+1] = toHost(av) end
    -- слоты приходят хосту типами хоста (ит. 42)
    local ok, map = pcall(tfn,
      { blk or (ctx and ctx.declBlock) or nil, nm or name }, hargs)
    if ok and type(map) == "table" then
      local norm = {}
      for k, v in pairs(map) do norm[k] = vFromLua(v, name) end
      return VInst(norm, name)
    end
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
-- имя сущности из токена: |имя|, v|имя|, tb|имя|, tl|имя|, plain
local function refName(tok)
  if not tok then return nil end
  return pipeVal(tok) or tok:match("^%w+|(.*)|$") or (tok:match("^%w+$") and tok) or nil
end

local function afterKeyword(text, kw)
  return trim(text:sub(#kw + 1))
end

-- исходник функции из тела-очереди: команды с ";" — для function.get и fft-roundtrip
local function bodySrc(body)
  local parts = {}
  for _, c in ipairs(body or {}) do parts[#parts+1] = c.text end
  return table.concat(parts, ";\n")
end

local function declareFunction(env, ctx, name, body, forceLocal, src)
  if isReservedFor(env, "func", name) then return end
  if name:match("^l%.") and not forceLocal then
    -- l.cf внутри блока — функция блока; вне блока l. несуществующее — молча
    local lname = name:match("^l%.cf%s*(.+)$") or name:match("^l%.(.+)$")
    if lname then
      local lblk = ctx and (ctx.inBlockDecl or ctx.declBlock)
      local B = lblk and getBlockData(env, lblk)
      if B then
        B.funcs = B.funcs or {}
        if B.funcs[lname] == nil then
          B.funcs[lname] = { body = body, declBlock = lblk,
                             lib = ctx and ctx.libName, src = src or bodySrc(body) }
        end
      end
    end
    return
  end
  local blk = name:match("^(%w+)%.")
  if forceLocal then
    -- l.cf-форма: внутри блока — функция блока, вне блока — несуществующее (молча)
    local lblk = ctx and ctx.inBlockDecl
    if lblk then
      local B = getBlockData(env, lblk)
      if B then
        B.funcs = B.funcs or {}
        if B.funcs[name] == nil then
          B.funcs[name] = { body = body, declBlock = lblk,
                            lib = ctx and ctx.libName, src = src or bodySrc(body) }
        end
      end
    end
    return
  end
  if not blk and ctx and ctx.inBlockDecl then
    local B = getBlockData(env, ctx.inBlockDecl)
    if B then
      B.funcs = B.funcs or {}
      if B.funcs[name] == nil then
        B.funcs[name] = { body = body, declBlock = ctx.inBlockDecl,
                          lib = ctx and ctx.libName, src = src or bodySrc(body) }
      end
    end
    return
  end
  if env.funcs[name] == nil then
    env.funcs[name] = { body = body, declBlock = blk or ctx and ctx.declBlock,
                        lib = ctx and ctx.libName, src = src or bodySrc(body) }
  end
end

-- запись в l.-приёмник: внутри блока — поле блока, в теле вызова (cf/co/cty) —
-- локаль вызова, иначе несуществующее (канон локальности)
local function writeLocalReceiver(env, ctx, name, value)
  local lblk = ctx and (ctx.inBlockDecl or ctx.declBlock)
  if lblk then
    local B = getBlockData(env, lblk)
    if B then B.vars[name] = value; return end
  end
  if ctx and (ctx.func or ctx.typ or ctx.op) then
    ctx.locals[name] = value
  end
end

local function execCmd(text, env, ctx)
  -- обычная команда
  local head = (firstWord(text) or ""):match("^([^>]+)") or ""
  local lbare = head:match("^l%.(%w+)$")
  if lbare == "cv" or lbare == "ct" then
    text = lbare .. " |l." .. text:sub(#head + 3)
    head = lbare
  end
  I.currentCmd = head

  if head == "cv" then
    local fromL = (firstWord(text) or ""):match("^l%.") ~= nil
    local rest = afterKeyword(text, "cv")
    local nameTok, r = nextTokStr(rest)
    local name = pipeVal(nameTok)
    if not name and nameTok then
      local vn = nameTok:match("^v|(.*)|$")
      if vn then
        local nv = getVar(env, ctx, vn)
        name = nv and valToStr(nv) or nil
      end
    end
    if name and fromL and not (ctx and (ctx.inBlockDecl or ctx.declBlock)) then
      if not (ctx and (ctx.func or ctx.typ or ctx.op)) then
        return -- l.cv вне блока и вне вызова — несуществующее: молча (канон)
      end
    end
    if name then
      r = trim(r or "")
      local v = VOID
      local expr = ""
      if r:sub(1, 1) == "=" then expr = trim(r:sub(2)) end
      if expr ~= "" then
        -- создание экземпляра типа: cv |x| = typename ...; — readWordTerm
        -- уже инстанцирует тип в выражении, второй вызов давал двойное тело
        -- vn: имя переменной в пределах cv (вердикт владельца)
        local saved = ctx and ctx.vn or nil
        if ctx then ctx.vn = name end
        v = evalExprStr(env, ctx, expr)
        if ctx then ctx.vn = saved end
      end
      declareVar(env, ctx, name, v)
    end
  elseif head == "set" then
    local target, expr = text:match("^set>v|([^|]+)|%s*=%s*(.*)$")
    if target and expr ~= nil then
      local saved = ctx and ctx.vn or nil
      if ctx then ctx.vn = target end -- vn в пределах set (вердикт владельца)
      setVar(env, ctx, target, evalExprStr(env, ctx, expr))
      if ctx then ctx.vn = saved end
    else
      local kind, name, expr2 = text:match("^set%s+|(%w+)|%s+([^=]+)%s*=%s*(.+)$")
      if kind == "variable" and name and expr2 then
        name = trim(name)
        local vn = name:match("^v|(.*)|$")
        if vn then
          local nv = getVar(env, ctx, vn)
          name = nv and valToStr(nv) or vn
        end
        if name ~= "" then
          local saved = ctx and ctx.vn or nil
          if ctx then ctx.vn = name end
          setVar(env, ctx, name, evalExprStr(env, ctx, expr2))
          if ctx then ctx.vn = saved end
        end
      end
    end
  elseif head == "variable.get" then
    local dest = text:match("^variable.get>v|([^|]+)|")
    local ws = splitArgs(afterKeyword(text, "variable.get"))
    local src = pipeVal(ws[2])
    if dest and src then
      local v = getVar(env, ctx, src)
      setVar(env, ctx, dest, (v ~= nil) and v or VOID)
    end
  elseif head == "variable.control" then
    local ws = splitArgs(afterKeyword(text, "variable.control"))
    local orig, twin = refName(ws[1]), refName(ws[2])
    if orig and twin and orig ~= "b" and not orig:find("%.") then
      env.twins[twin] = resolveTwin(env, orig)
    end
  elseif head == "variable.control" or head == "control" then
    -- control — синоним variable.control (вердикт открытого пункта)
    local ws = splitArgs(afterKeyword(text, head))
    local orig, twin = refName(ws[1]), refName(ws[2])
    if orig and twin and orig ~= "b" and not orig:find("%.") then
      env.twins[twin] = resolveTwin(env, orig)
    end
  elseif head == "table.control" then
    local ws = splitArgs(afterKeyword(text, "table.control"))
    local orig, twin = refName(ws[1]), refName(ws[2])
    if orig and twin and orig ~= "b" and not orig:find("%.") then
      env.twins[twin] = resolveTwin(env, orig)
    end
  elseif head == "transform" then
    local dest = text:match("^transform>v|([^|]+)|")
    local rest = text:match("^transform>v|[^|]+|%s*(.+)$")
    if dest and rest then
      local ws = splitArgs(rest)
      local v = evalSingle(env, ctx, ws[1] or "")
      local ty = pipeVal(ws[2]) or ""
      local out = VOID
      if ty == "number" then
        if v.t == "void" then out = VNum(0)
        elseif v.t == "number" then out = v
        elseif v.t == "bool" then out = VNum(v.v and 1 or 0)
        else
          local n = tonumber_str(valToStr(v)) or tonumber(valToStr(v))
          out = VNum(n or 0)
        end
      elseif ty == "bool" then
        if v.t == "void" then out = VBool(false)
        elseif v.t == "bool" then out = v
        elseif v.t == "number" then out = VBool(v.v ~= 0)
        else out = VBool(valToStr(v) == "true") end
      elseif ty == "symbol" then
        if v.t == "void" then out = VSym(" ")
        else
          local str = valToStr(v)
          out = VSym(#str > 0 and str:sub(1, utf8len(str)) or " ")
        end
      elseif ty == "text" then
        if v.t == "void" then out = VText(" ") else out = VText(valToStr(v)) end
      end
      setVar(env, ctx, dest, out)
    end
  elseif head == "type" then
    local dest = text:match("^type>v|([^|]+)|")
    local rest = text:match("^type>v|[^|]+|%s*(.+)$")
    if dest and rest then
      local v = evalExprStr(env, ctx, rest)
      local tn = v and ((v.t == "inst" and v.tn) or v.t) or "void"
      setVar(env, ctx, dest, VText(tn))
    end
  elseif head == "ct" then
    local rest = afterKeyword(text, "ct")
    local nameTok, r = nextTokStr(rest)
    local name = pipeVal(nameTok)
    if name and r and trim(r):sub(1, 1) == "=" then
      local saved = ctx and ctx.tn or nil
      if ctx then ctx.tn = name end -- tn в пределах ct (вердикт владельца)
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
      if ctx then ctx.tn = saved end
    end
  elseif head == "table.add" then
    local kind, name = text:match("^table.add>(t[bl])|([^|]+)|")
    local rest = text:match("^table.add>t[bl]|[^|]+|%s*(.+)$")
    if not kind then
      -- форма без приёмника: table.add |имя| |значение|; — тот же append
      local ws0 = splitArgs(afterKeyword(text, "table.add"))
      name = pipeVal(ws0[1])
      rest = ws0[2]
      kind = name and rest and "tb" or nil
    end
    if kind and name and rest then
      local v = evalExprStr(env, ctx, rest)
      local list = getTable(env, ctx, name)
      if list then
        if v and v.t == "tl" then
          local inner = getTable(env, ctx, v.v)
          v = inner and VTab(copyList(inner)) or VOID
        end
        if v and v.t == "table" then v = VOID end -- вложенность запрещена (вердикт)
        list[#list+1] = v
      end
    end
  elseif head == "tableToText" then
    local dest = text:match("^tableToText>v|([^|]+)|")
    local rest = trim(text:match("^tableToText>v|[^|]+|%s*(.+)$") or "")
    local nm = refName(splitArgs(rest)[1])
    local list = nm and getTable(env, ctx, nm)
    if dest then
      setVar(env, ctx, dest,
        VText("minusTable " .. (list and serializeList(list) or "") .. ";"))
    end
  elseif head == "textToTable" then
    local dest = text:match("^textToTable>tb|([^|]+)|")
    local rest = trim(text:match("^textToTable>tb|[^|]+|%s*(.+)$") or "")
    local src
    local tok = splitArgs(rest)[1]
    local vn = tok and tok:match("^v|(.*)|$")
    if vn then
      local sv = getVar(env, ctx, vn)
      src = sv and valToStr(sv) or ""
    else
      src = pipeVal(tok) or ""
    end
    if dest then
      -- те же условия распознавания, что у автопарсера: маркер minusTable + ;
      -- создание через declareTable: резервирование хоста и блоки уважаются
      local list = isMinusTable(src) and parseTransport(src) or {}
      declareTable(env, ctx, dest, list)
    end
  elseif head == "toshare" then
    -- toshare (вердикт владельца): разделение строки по разделителю;
    -- результат — таблица кусков В ВИДЕ ТЕКСТА (транспорт minusTable ...;):
    -- приёмник-таблица >tb| — автопарсер дописывает куски в таблицу,
    -- приёмник-переменная >v| — транспорт остаётся текстом;
    -- разделитель не найден — один кусок (вся строка), пустые куски
    -- сохраняются, пустой разделитель/нет источника — пустой транспорт
    local dest = text:match("^toshare>(%w+|[^|]+|)")
    local rest = trim(text:match("^toshare>%w+|[^|]+|%s*(.+)$") or "")
    if dest then
      local ws = splitArgs(rest)
      local delim = ws[1] and valToStr(evalSingle(env, ctx, ws[1])) or ""
      local src = ws[2] and valToStr(evalSingle(env, ctx, ws[2])) or nil
      local parts = {}
      if src ~= nil and delim ~= "" then
        local i = 1
        while i <= #src do
          local s, e = src:find(delim, i, true)
          if not s then break end
          parts[#parts+1] = VText(src:sub(i, s - 1))
          i = e + 1
        end
        parts[#parts+1] = VText(src:sub(i))
      end
      writeReceiver(env, ctx, dest,
        VText("minusTable " .. serializeList(parts) .. ";"))
    end
  elseif head == "len" then
    -- len (вердикт владельца): размер текста в символах (UTF-8);
    -- len>v|n| |текст|; — число в приёмник; источник может быть переменной;
    -- void-источник или нет аргумента — 0; невалидная UTF-8 последовательность — байты
    local dest = text:match("^len>(%w+|[^|]+|)")
    local rest = trim(text:match("^len>%w+|[^|]+|%s*(.+)$") or "")
    if dest then
      local v = rest ~= "" and evalSingle(env, ctx, splitArgs(rest)[1]) or VOID
      local n = 0
      if v and v.t ~= "void" then
        local s = valToStr(v)
        local u = utf8 and utf8.len(s)
        n = (u == nil) and #s or u
      end
      writeReceiver(env, ctx, dest, VNum(n))
    end
  elseif head == "table.del" or head == "table.delete" then
    -- одна команда (table.del — сокращение table.delete, вердикт владельца):
    -- удаление со сдвигом, плотно, индексы после удаляемого сдвигаются влево
    local ws = splitArgs(afterKeyword(text, head))
    local name, idxT = pipeVal(ws[1]), ws[2]
    local list = name and getTable(env, ctx, name)
    local idx = idxT and tonumber_str(valToStr(evalSingle(env, ctx, idxT)))
    if list and idx then
      local maxI = tabMax(list)
      if idx >= 1 and idx <= maxI then
        for i = idx, maxI - 1 do list[i] = list[i + 1] end
        list[maxI] = nil
      end
    end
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
      local maxI = tabMax(list)
      for i = 1, maxI do
        local e = list[i]
        if e ~= nil and not (e.t == "void") then out[#out+1] = e end
      end
      for i = 1, maxI do list[i] = nil end
      for i, e in ipairs(out) do list[i] = e end
    end
  elseif head == "table.get" then
    -- элемент по индексу; без индекса — длина (вся таблица текстом — только tableToText)
    local dest = text:match("^table.get>v|([^|]+)|")
    local ws = splitArgs(afterKeyword(text, "table.get"))
    local src = pipeVal(ws[2])
    local list = src and getTable(env, ctx, src)
    if dest then
      local out
      if ws[3] then
        local iv = evalSingle(env, ctx, ws[3])
        local idx = iv and tonumber_str(valToStr(iv))
        local e = (list and idx) and list[idx] or nil
        out = (e ~= nil) and e or VOID
      else
        out = VNum(list and tabMax(list) or 0)
      end
      setVar(env, ctx, dest, out)
    end
  elseif head == "tb" or head == "tl" or head == "fl" or head == "vl" or head == "bl" then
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
      declareFunction(env, ctx, name, cmds2, nil, srctext)
    end
  elseif head == "function.call" then
    local target, rest = text:match("^function.call>(%S+)%s+(.+)$")
    if not target then rest = afterKeyword(text, "function.call") end
    local ws = splitArgs(rest)
    local name = pipeVal(ws[1])
    if not name and ws[1] then
      local vn = ws[1]:match("^v|(.*)|$")
      if vn then
        local fv = getVar(env, ctx, vn)
        name = fv and ((fv.t == "fl" and fv.v) or valToStr(fv)) or vn
      else
        -- имя-выражение: tb|arg|^|1|, литерал, ссылка
        local fv = evalSingle(env, ctx, ws[1])
        name = fv and ((fv.t == "fl" and fv.v) or (fv.t ~= "void" and valToStr(fv) or nil)) or nil
      end
    end
    if name then
      local args = {}
      for i = 2, #ws do
        local pv = pipeVal(ws[i])
        if pv then
          local v = getVar(env, ctx, pv)
          args[#args+1] = (v ~= nil) and v or parseLiteral(pv)
        else
          args[#args+1] = evalSingle(env, ctx, ws[i])
        end
      end
      local res = callFunction(env, ctx, name, args)
      if target then
        local lname = target:match("^l%.v|(.*)|$")
        if lname then
          writeLocalReceiver(env, ctx, lname, res)
        else
          writeReceiver(env, ctx, target, res)
        end
      end
    end
  elseif head == "function.get" then
    -- исходный код функции по имени (как text); круговой ход function.get -> fft
    local dest = text:match("^function.get>v|([^|]+)|")
    local ws = splitArgs(afterKeyword(text, "function.get"))
    local name = pipeVal(ws[2])
    if dest and name then
      local f = env.funcs[name]
      if not f then
        local blk, fn = name:match("^(.-)%.(.+)$")
        if blk == "b" then blk = ctx and ctx.declBlock end -- b.имя — свой блок
        local B = blk and env.blocks[blk]
        if B and B.funcs then f = B.funcs[fn] end
      end
      if not f then
        for _, lenv in pairs(I.libs) do
          if lenv.funcs[name] then f = lenv.funcs[name]; break end
        end
      end
      setVar(env, ctx, dest, VText(f and f.src or ""))
    end
  elseif head == "write" then
    local rest = afterKeyword(text, "write")
    if rest ~= "" then
      local whole = trim(rest)
      local first = whole:match("^([%w_.]+)")
      local isCmd = first and first ~= "true" and first ~= "false" and first ~= "void"
        and (BUILTIN[first] or env.funcs[first] ~= nil) or false
      local parts = isCmd and { whole } or splitTransport(whole)
      local outs = {}
      for _, part in ipairs(parts) do -- write |a|, |b|; — печатает оба; команда с запятой-аргументами — цельно
        local v = evalExprStr(env, ctx, part)
        outs[#outs+1] = (v.t == "void") and " " or valToStr(v) -- write ?; — пробел
      end
      -- вывод — команда хост-хуку: minus({блок, "write", nil}, строки);
      -- нет хука или отказ — молча, вывод теряется (вердикт владельца)
      local cb = getHostCb()
      if cb then pcall(cb, { (ctx and ctx.declBlock) or nil, "write", nil }, outs) end
    end
  elseif head == "get" then
    local target = text:match("^get>(%S+)")
    if target then
      -- чтение — команда хост-хуку: minus({блок, "get", nil}, {}); результат —
      -- строка; нет хука, отказ или nil — закон void (вердикт владельца)
      local line = nil
      local cb = getHostCb()
      if cb then
        local okc, status, result = pcall(cb, { (ctx and ctx.declBlock) or nil, "get", nil }, {})
        if okc and status and result ~= nil then line = tostring(result) end
      end
      local v = (line == nil) and VOID or VText(line)
      local lname = target:match("^l%.v|(.*)|$")
      if lname then
        writeLocalReceiver(env, ctx, lname, v)
      else
        local vn = target:match("^v|(.*)|$")
        if vn then setVar(env, ctx, vn, v) end
      end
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
      if name ~= "b" then
        local blk, key = name:match("^(.-)%.(.+)$")
        local B = blk and getBlockData(env, blk)
        if B then
          B.vars[key] = nil -- блок.имя: поле блока
        else
          name = resolveTwin(env, name)
          for tw, o in pairs(env.twins) do
            if o == name then env.twins[tw] = nil end
          end
          env.vars[name] = nil
          if ctx and ctx.locals then ctx.locals[name] = nil end
        end
      end
    elseif kind == "tl" then
      local blk, key = name:match("^(.-)%.(.+)$")
      local B = blk and getBlockData(env, blk)
      if B then
        B.tabs[key] = nil -- блок.имя: таблица блока
      else
        name = resolveTwin(env, name)
        for tw, o in pairs(env.twins) do
          if o == name then env.twins[tw] = nil end
        end
        env.tabs[name] = nil
        if ctx and ctx.localTabs then ctx.localTabs[name] = nil end
      end
    elseif kind == "fl" then env.funcs[name] = nil
    elseif kind == "bl" then
      -- bl|b| — базовая сущность: молча игнорируется
      if name ~= "b" then env.blocks[name] = nil end
    elseif kind == "tyl" then env.types[name] = nil
    elseif kind == "ol" then env.ops[name] = nil
    end
  elseif head == "return" then
    if ctx and (ctx.func or ctx.op or ctx.typ) then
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
    -- вызов функции: имя |a|, |b|; | function.имя |a|; | блок.имя |a|;
    -- один аргумент -> arg и arg1, несколько -> arg1..argN
    -- (поиск также в изолированных библиотеках: вызов разрешён)
    local fname = head
    local dotblk, dotfn = head:match("^(.-)%.(.+)$")
    if dotblk == "function" then
      fname = dotfn -- function.имя — вызов при конфликте с командой
    elseif dotblk and not env.funcs[head] then
      fname = dotfn -- блок.имя — функция блока (она же глобальна)
    end
    local fenv = env
    if not env.funcs[fname] then
      for _, lenv in pairs(I.libs) do
        if lenv.funcs[fname] then fenv = lenv; break end
      end
    end
    local lookup = (dotblk == "b") and (ctx and ctx.declBlock) or dotblk
    local function blockFn(blk, fn)
      local B = blk and env.blocks[blk]
      return (B and B.funcs and B.funcs[fn]) and true or false
    end
    local bfn = lookup and dotfn and blockFn(lookup, dotfn)
    local lexname
    if not fenv.funcs[fname] and not bfn then
      -- голое имя внутри функции блока — сосед по лексической привязке (как b.)
      local lblk = ctx and ctx.declBlock
      if lblk and blockFn(lblk, fname) then lexname = lblk .. "." .. fname end
    end
    if fenv.funcs[fname] or bfn or lexname then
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
      if fenv.funcs[fname] then
        callFunction(fenv, ctx, fname, args)
      elseif bfn then
        callFunction(env, ctx, lookup .. "." .. dotfn, args)
      else
        callFunction(env, ctx, lexname, args)
      end
    end
    -- иначе — закон несуществующей команды: уже отдана hook
  end

  -- распространение skip/stop вверх (циклы смотрят и вычитают)
end

-- ===========================================================================
-- Конвейер (канон Build 2): плоская очередь команд, if — препроцессор
-- очереди без кадра стека, циклы и функции — рекурсивный runCmds
-- ===========================================================================

-- объявления-команды внутри block (код не выполняется)
local function isDeclCmd(text)
  local h = (firstWord(text) or ""):match("^([^>]+)") or ""
  return h == "cv" or h == "ct" or h == "l.cv" or h == "l.ct"
end

-- объявления-блоки: cf, fft, block, cty/createType, co/createOperation
local function declareBlk(head, text, body, llocal, env, ctx)
  if head == "cf" then
    local name = pipeVal(splitArgs(afterKeyword(text, "cf"))[1])
    if name then declareFunction(env, ctx, name, body, llocal) end
  elseif head == "fft" then
    local ws = splitArgs(afterKeyword(text, "fft"))
    local name = pipeVal(ws[1])
    local codeVar = ws[2] and ws[2]:match("^v|(.*)|$")
    if name and codeVar then
      local src = getVar(env, ctx, codeVar)
      local t = src and valToStr(src) or ""
      local errs = {}
      local fcmds = splitCommands(t, 1, errs)
      declareFunction(env, ctx, name, fcmds, llocal, t)
    end
  elseif head == "block" then
    local name = pipeVal(splitArgs(afterKeyword(text, "block"))[1])
    if name and not isReservedFor(env, "block", name) and not env.blocks[name] then
      env.blocks[name] = { vars = {}, tabs = {}, funcs = {} }
      local nctx = {}
      for k, v in pairs(ctx) do nctx[k] = v end
      nctx.inBlockDecl = name
      nctx.declBlock = name
      runCmds(body, env, nctx, true) -- внутри блока только объявления
    end
  elseif head == "createType" or head == "cty" or head == "createOperation" or head == "co" then
    local name = pipeVal(splitArgs(afterKeyword(text, head))[1])
    if name then
      if head == "createType" or head == "cty" then
        if not isReservedFor(env, "type", name) then
          local def = { body = body, fields = collectTypeFields(body) }
          env.types[name] = def
          if ctx and ctx.inBlockDecl then
            env.types[ctx.inBlockDecl .. "." .. name] = def
          end
        end
      else
        if not isReservedFor(env, "op", name) then
          if ctx and ctx.inBlockDecl then
            -- операция блока: снаружи только по квалификатору _блок.имя_ (вердикт владельца)
            env.ops[ctx.inBlockDecl .. "." .. name] = body
          else
            env.ops[name] = body
          end
        end
      end
    end
  end
end

-- for: границы вычисляются заново на каждом исполнении, тело — конвейером
local function runFor(text, body, env, ctx)
  ensureLocals(ctx)
  local vals = {}
  for _, t in ipairs(tokenizeExpr(afterKeyword(text, "for"))) do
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
      runCmds(body, env, ctx)
      ctx.locals["it"] = prevIt
    end
    if I.signal then return end
    i = i + 1
    count = count + 1
    if minus.infinityLimit and count > minus.infinityLimit then break end
  end
  I.skipCount = 0 -- незавершённый skip поглощается циклом
end

-- разбор ссылки возврата из первого токена команды: cmd>v|res|
local function parseCmdRef(text)
  local head = nextTokStr(text)
  local lb = head:match("^l%.(%w+)$")
  local eff = lb or head
  local cname, target = eff:match("^(.-)>(.+)$")
  return cname or eff, (target and target ~= "") and target or nil
end

-- запись результата по приёмнику: v|имя| — переменная, tb|/tl| — таблица (append),
-- tb|имя|^|i| — запись по индексу; автопарсер: таблица-приёмник без индекса и
-- значение-текст с маркером minusTable...; разбирается в таблицу, без ; — текст
writeReceiver = function(env, ctx, target, value)
  if not target then return end
  local kind, name = target:match("^(%w+)|(.*)|$")
  if (kind == "tb" or kind == "tl") and name then
    local idx
    local n2, i2 = name:match("^(.+)%|%^(.+)$")
    if n2 then name, idx = n2, i2 .. "|" end
    local list = getTable(env, ctx, name)
    if not list then
      declareTable(env, ctx, name, {})
      list = getTable(env, ctx, name)
    end
    if not list then return end
    if idx then
      local iv = evalExprStr(env, ctx, idx)
      local i = iv and tonumber_str(valToStr(iv))
      if i then list[i] = value end
      return
    end
    if value and value.t == "tl" then
      -- авторазрешение ссылки (вердикт владельца): возврат ссылки в приёмник-таблицу
      -- без индекса — элементы источника дописываются в приёмник, без текстового
      -- roundtrip; имя ищется глобально и в блоках (блок.имя, b.имя) через getTable
      local src = getTable(env, ctx, value.v)
      if src then
        local maxI = tabMax(src)
        for i = 1, maxI do
          local e = src[i]
          if e and e.t == "table" then e = VOID end -- вложенность запрещена
          list[#list+1] = e
        end
      else
        list[#list+1] = VOID -- ссылка не разрешилась: закон void
      end
      return
    end
    if value and value.t == "table" then value = VOID end -- вложенность запрещена
    if value and value.t == "text" and isMinusTable(valToStr(value)) then
      local parsed = parseTransport(valToStr(value))
      for _, e in ipairs(parsed) do list[#list+1] = e end
      return
    end
    list[#list+1] = value
    return
  end
  setVar(env, ctx, refName(target), value)
end

-- V-значение из ответа хоста
local function toHostValue(r)
  if r == nil then return VOID end
  if type(r) == "table" and r.t then return r end
  if type(r) == "number" then return VNum(r) end
  if type(r) == "boolean" then return VBool(r) end
  if type(r) == "table" then return VInst(r, nil) end
  return VText(tostring(r))
end

-- колбэк хоста для обычной команды: minus(cmd, args, body) -> status, result
-- true  — обработано хостом (или закон void для неизвестной),
-- false — исполняет ядро (manual, либо хост отклонил)
local function hostCallCmd(text, env, ctx, line)
  local cname, target = parseCmdRef(text)
  local gate = minus._manual or not BUILTIN[cname]
  if cname == "write" or cname == "get" or cname == "add" then return false end
  -- write/get/add всегда через ветки ядра ниже: хук вызывается один раз
  if not gate then return false end -- встроенная вне manual: исполняет ядро

  -- имя относится к ядру: пользовательская/локальная/блочная/библиотечная функция
  local function isCoreName(n)
    if env.funcs[n] then return true end
    if ctx and ctx.localFuncs and ctx.localFuncs[n] then return true end
    -- функция блока по голому имени: лексическая привязка (как b.)
    if ctx and ctx.declBlock then
      local B = env.blocks[ctx.declBlock]
      if B and B.funcs and B.funcs[n] then return true end
    end
    if n:find(".", 1, true) then return true end -- блок.функция, блок.тип
    for _, lenv in pairs(I.libs) do
      if lenv.funcs[n] then return true end
    end
    return false
  end

  local rest = select(2, nextTokStr(text))
  local args = splitArgs(rest)
  local cmd = { (ctx and ctx.declBlock) or nil, cname, target }

  -- хук неизвестных команд (вердикт владельца): программа объявляет cf |unknown|;
  -- ядро вызывает unknown(...): tb|arg|^|1| — имя команды, ^|2|..^|N| — аргументы;
  -- проверка существования обязательна — нет функции, прежний закон (молча, void)
  local function runProgramHook()
    if not env.funcs["unknown"] then return false end
    local hargs = { VText(cname) }
    for _, w in ipairs(args) do hargs[#hargs+1] = evalSingle(env, ctx, w) end
    local r = callFunction(env, { locals = {}, declBlock = ctx and ctx.declBlock },
      "unknown", hargs)
    writeReceiver(env, ctx, target, (r and r.t ~= "void") and r or VOID)
    return true
  end

  local cb = getHostCb()
  if minus._manual then
    -- режим контроля: колбэк видит каждую команду; отказ — исполняет ядро
    if cb then
      local okc, status, result = pcall(cb, cmd, args, nil)
      if okc and status then
        writeReceiver(env, ctx, target, toHostValue(result))
        return true
      end
    end
    return false
  end

  if isCoreName(cname) then return false end -- пользовательская функция: ядро
  if not cb then
    if runProgramHook() then return true end
    if target then writeReceiver(env, ctx, target, VOID) end
    return true -- несуществующая команда: молча
  end
  local okc, status, result = pcall(cb, cmd, args, nil)
  if not okc then status = nil end
  if status then
    writeReceiver(env, ctx, target, toHostValue(result))
    return true
  end
  if runProgramHook() then return true end
  if target then writeReceiver(env, ctx, target, VOID) end
  return true -- хост отклонил: молча, приёмник получает void
end

-- конвейер: исполняет очередь команд; тела блоков не мутируются
function runCmds(cmds, env, ctx, declOnly)
  local pos = 1
  while pos <= #cmds do
    local c = cmds[pos]
    local text = c.text
    local head = cmdHeadName(text)
    local llocal = false
    local lbare = (firstWord(text) or ""):match("^l%.(%w+)$")
    if lbare and head == lbare and (OPENERS[lbare] or minus.endCommands[lbare]) then
      text = text:sub(3)
      llocal = true
    end
    if head == "if" then
      local body, els, npos = collectUntil(cmds, pos + 1, true)
      local cb0 = getHostCb()
      if cb0 then
        local rest = select(2, nextTokStr(text))
        pcall(cb0, { (ctx and ctx.declBlock) or "", "if", nil }, splitArgs(rest), body)
      end
      local cond = evalCondStr(env, ctx, afterKeyword(text, "if"))
      local branch = truthy(cond) and body or els
      if branch and #branch > 0 then
        -- выбранная ветка вставляется в начало очереди, без кадра стека
        local newCmds = {}
        for i = 1, pos - 1 do newCmds[i] = cmds[i] end
        local n = pos - 1
        for _, bc in ipairs(branch) do n = n + 1; newCmds[n] = bc end
        for i = npos, #cmds do n = n + 1; newCmds[n] = cmds[i] end
        cmds = newCmds
      else
        pos = npos
      end
    elseif head == "for" then
      local body, _, npos = collectUntil(cmds, pos + 1, false)
      local cb0 = getHostCb()
      if cb0 then
        local rest = select(2, nextTokStr(text))
        pcall(cb0, { (ctx and ctx.declBlock) or "", "for", nil }, splitArgs(rest), body)
      end
      runFor(text, body, env, ctx)
      pos = npos
    elseif head == "inf" then
      local body, _, npos = collectUntil(cmds, pos + 1, false)
      local cb0 = getHostCb()
      if cb0 then
        local rest = select(2, nextTokStr(text))
        pcall(cb0, { (ctx and ctx.declBlock) or "", "inf", nil }, splitArgs(rest), body)
      end
      ensureLocals(ctx)
      local count = 0
      while true do
        if I.stopCount > 0 then I.stopCount = I.stopCount - 1; break end
        if I.skipCount > 0 then
          I.skipCount = I.skipCount - 1
        else
          runCmds(body, env, ctx)
        end
        if I.signal then return end
        count = count + 1
        if minus.infinityLimit and count >= minus.infinityLimit then break end
      end
      I.skipCount = 0 -- незавершённый skip поглощается циклом
      pos = npos
    elseif OPENERS[head] then
      local body, _, npos = collectUntil(cmds, pos + 1, false)
      local cb0 = getHostCb()
      if cb0 then
        local rest = select(2, nextTokStr(text))
        pcall(cb0, { (ctx and ctx.declBlock) or "", head, nil }, splitArgs(rest), body)
      end
      if not (declOnly and head == "block") then -- вложенный block запрещён
        declareBlk(head, text, body, llocal, env, ctx)
      end
      pos = npos
    elseif minus.endCommands[head] then
      local body, _, npos = collectUntil(cmds, pos + 1, false)
      local cname2, target2 = parseCmdRef(text)
      local cb2 = getHostCb()
      if cb2 then
        local rest = select(2, nextTokStr(text))
        local args2 = splitArgs(rest)
        local okc, status, result =
          pcall(cb2, { (ctx and ctx.declBlock) or "", head, target2 }, args2, body)
        if okc and status then
          writeReceiver(env, ctx, target2, toHostValue(result))
        end
      end
      pos = npos
    else
      if not declOnly or isDeclCmd(text) then
        -- голый вызов типа как команда: имя|data|^|argument|; — тело исполняется,
        -- результат отбрасывается (тип как процедура); имена cty и хост-типов
        local th = text:match("^([%w%.]+)")
        local isCmdRef = th and text:sub(#th + 1, #th + 1) == ">"
        if th and not isCmdRef and (env.types[th] or (not BUILTIN[th] and getMinusTypeFn())) then
          local toks = tokenizeExpr(text)
          if toks[1] and toks[1].k == "word" and toks[1].s == th then
            local targs = {}
            for i2 = 2, #toks do
              if toks[i2].k == "val" then
                local vv = getVar(env, ctx, toks[i2].s)
                targs[#targs+1] = (vv ~= nil) and vv or parseLiteral(toks[i2].s)
              end
            end
            instantiateType(env, ctx, th, targs)
          end
        end
        if not hostCallCmd(text, env, ctx, c.line) then
          execCmd(text, env, ctx)
        end
      end
      pos = pos + 1
    end
    if I.signal then return end
    if I.stopCount > 0 or I.skipCount > 0 then return end
  end
end

-- ===========================================================================
-- Библиотеки
-- ===========================================================================

function loadLibrary(env, ctx, name, isGlobal)
  local cacheKey = name .. (isGlobal and "#g" or "#i")
  if I.libCache[cacheKey] then return end -- повторный add идемпотентен
  -- ядро не читает файлы: источник — из загруженного кода или команда
  -- хост-хуку minus({блок, "add", nil}, {имя, режим}); нет — тихий отказ
  local src = I.libSrc and I.libSrc[name] or nil
  if not src then
    local cb = getHostCb()
    if cb then
      local okc, status, result =
        pcall(cb, { (ctx and ctx.declBlock) or "", "add", nil }, { name, isGlobal }, nil)
      if okc and status and type(result) == "string" then src = result end
    end
  end
  if not src then return end
  local kind, lname, body, line0 = extractProgram(src)
  if not body then return end
  local errs = {}
  local cmds = splitCommands(body, line0 or 1, errs)
  if isGlobal then
    local nctx = { libName = lname, locals = {} }
    runCmds(cmds, env, nctx)
    I.libCache[cacheKey] = true
  else
    local lenv = newEnv(lname, "LIBRARY")
    local nctx = { libName = lname, locals = {} }
    runCmds(cmds, lenv, nctx)
    I.libs[lname] = lenv
    I.libCache[cacheKey] = true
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
  if I.namedSrc and I.namedSrc[src] then src = I.namedSrc[src] end -- имя программы
  local errs = {}
  local kind, name, body = extractProgram(src)
  if kind == "unterminated" then
    errs[#errs+1] = { line = 1, arg = "program", message = "_MINUS not closed by _END_" }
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
      errs[#errs+1] = { line = c.line, arg = firstWord(c.text) or "cmd", message = "unterminated pipe | in command" }
    end
  end

  local function nameOf(head, text)
    local after = afterKeyword(text, head)
    return pipeVal((splitArgs(after))[1])
  end

  local function staticWalk(cmds, inFunc, inBlock)
    local pos = 1
    while pos <= #cmds do
      local c = cmds[pos]
      local text = c.text
      local head0 = firstWord(text) or ""
      local head = cmdHeadName(text)
      local lbare = head0:match("^l%.(%w+)$")
      local effHead = head
      if head == "end" then
        errs[#errs+1] = { line = c.line, arg = "end", message = "end; without opening command" }
        pos = pos + 1
      elseif head == "else" then
        errs[#errs+1] = { line = c.line, arg = "else", message = "else; outside if" }
        pos = pos + 1
      elseif OPENERS[effHead] or minus.endCommands[effHead] then
        local ltext = lbare and text:sub(3) or text
        if effHead == "block" then
          local nm = nameOf("block", ltext)
          if inBlock then
            errs[#errs+1] = { line = c.line, arg = effHead, message = "blocks cannot be nested" }
          end
          if nm == "b" then
            errs[#errs+1] = { line = c.line, arg = effHead, message = "cannot create block b: it exists" }
          elseif nm == "l" or nm == "local" then
            errs[#errs+1] = { line = c.line, arg = effHead, message = "block name reserved: " .. nm }
          elseif minus.blocks[nm] then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "block name reserved by host: " .. nm }
          elseif nm and nm:find(".", 1, true) then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "block name contains dot: " .. nm }
          end
        elseif effHead == "cf" then
          local nm = nameOf("cf", ltext)
          if minus.functions[nm] then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "function name reserved by host: " .. nm }
          elseif nm and nm:find(">", 1, true) then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "function name contains '>': " .. nm }
          end
        elseif effHead == "createType" or effHead == "cty" then
          local nm = nameOf(effHead, ltext)
          if hostHas(minus.types, nm) then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "type name reserved by host: " .. nm }
          end
        elseif effHead == "co" or effHead == "createOperation" then
          local nm = nameOf(effHead, ltext)
          if hostHas(minus.operations, nm) then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "operation name reserved by host: " .. nm }
          elseif nm and nm:find("_", 1, true) then
            errs[#errs+1] = { line = c.line, arg = effHead, message =
              "operation name contains '_': " .. nm }
          end
        end
        local body, els, npos, closed = collectUntil(cmds, pos + 1, effHead == "if")
        if not closed then
          errs[#errs+1] = { line = c.line, arg = effHead, message =
            "block '" .. effHead .. "' not closed by end;" }
        end
        if not (effHead == "block" and inBlock) then
          local ninF = inFunc or (effHead == "cf" or effHead == "fft"
            or effHead == "createType" or effHead == "cty"
            or effHead == "co" or effHead == "createOperation")
          local ninB = inBlock or (effHead == "block")
          staticWalk(body, ninF, ninB)
        end
        if els then staticWalk(els, inFunc, inBlock) end
        pos = npos
      else
        local nm2 = lbare or head
        if nm2 == "cv" or nm2 == "ct" then
          local ltext2 = lbare and text:sub(3) or text
          local nm = nameOf(nm2, ltext2)
          if nm == "b" then
            errs[#errs+1] = { line = c.line, arg = nm2, message =
              "cannot create base entity: " .. nm2 .. " |b|" }
          elseif hostHas(minus.commands, nm) then
            errs[#errs+1] = { line = c.line, arg = nm2, message =
              "name reserved by host: " .. nm }
          end
        elseif head == "return" and not inFunc then
          errs[#errs+1] = { line = c.line, arg = head, message = "return only inside functions" }
        elseif head == "delete" then
          local kind2, nm = (splitArgs(text)[2] or ""):match("^(%w+)|(.*)|$")
          if kind2 == "bl" and nm == "b" then
            errs[#errs+1] = { line = c.line, arg = head, message =
              "base entity cannot be deleted: delete bl|b|" }
          end
        end
        pos = pos + 1
      end
    end
  end
  staticWalk(cmds, false, false)
  local out = {}
  for _, e in ipairs(errs) do
    out[#out+1] = "Error on line " .. tostring(e.line or 0)
      .. " in argument " .. tostring(e.arg or "?") .. ": " .. tostring(e.message)
  end
  return out
end

-- ===========================================================================
-- Запуск
-- ===========================================================================

function minus.setInfinityLimit(n)
  minus.infinityLimit = n
end

function minus.manual(b)
  minus._manual = b and true or false
end

function minus.setDepthLimit(n)
  minus.depthLimit = n
end

-- регистрация всех модулей исходника (LIBRARY и PROGRAM) по именам
local function registerSource(src)
  if type(src) ~= "string" then return end
  local rest = src
  for _ = 1, 100 do
    local kind, name, body, line0, tail = extractProgram(rest)
    if not name or kind == "unterminated" then break end
    local moduleText = "_MINUS " .. kind .. " " .. name .. "\n" .. (body or "") .. "\n_END_\n"
    I.namedSrc[name] = moduleText
    if kind == "LIBRARY" then I.libSrc[name] = moduleText end
    if not tail then break end
    rest = tail
  end
end

function minus.set(code)
  minus._stored = code
  minus._sources = minus._sources or {}
  minus._sources[#minus._sources+1] = code
  registerSource(code)
end

-- Lua-значение из V-значения (void -> nil)
local function luaValue(v)
  if v == nil or v.t == "void" then return nil end
  if v.t == "number" or v.t == "bool" or v.t == "text" or v.t == "symbol" then
    return v.v
  end
  return nil
end

-- minus.start(name): запуск по имени (minus.set) или по исходнику;
-- возвращает значение stopProgram напрямую (или void -> nil)
function minus.start(code)
  local src = (code and I.namedSrc[code]) or code or minus._stored
  if not src then return nil end
  minus.lastError = nil
  resetState()
  for _, src0 in ipairs(minus._sources or {}) do registerSource(src0) end
  registerSource(src)
  local kind, name, body, line0 = extractProgram(src)
  if kind == "unterminated" then
    minus.lastError = "_MINUS not closed by _END_"
    return nil
  end
  if not body then body = src; name = "program" end
  local errs = {}
  local cmds = splitCommands(body, line0 or 1, errs)
  I.env = newEnv(name or "program", (kind == "LIBRARY") and "LIBRARY" or "PROGRAM")
  if name then I.namedSrc[name] = src end
  local ok, res = pcall(runCmds, cmds, I.env, { libName = name, locals = {} })
  if not ok then
    minus.lastError = tostring(res)
    return nil
  end
  local stopValue
  if I.signal and I.signal.type == "stop" then
    stopValue = I.signal.value or VOID
    -- stopProgram печатает значение — тоже команда хост-хуку; без хука — молча
    local cb = getHostCb()
    if cb then pcall(cb, { nil, "write", nil }, { valToStr(stopValue) }) end
  end
  I.signal = nil
  if I.stopCount > 0 then I.stopCount = 0 end
  return luaValue(stopValue)
end

-- minus.call(имя, ...) — вызов функции программы хостом/библиотекой (хук).
-- Проверка существования обязательна: нет функции — nil, "hook 'имя' not found".
function minus.call(name, ...)
  if type(name) ~= "string" then
    return nil, "hook name must be text"
  end
  local found = false
  if I.env then
    found = I.env.funcs[name] ~= nil
    if not found then
      local blk, fn = name:match("^(.-)%.(.+)$")
      local B = blk and I.env.blocks[blk]
      found = (B and B.funcs and B.funcs[fn] ~= nil) or false
    end
    if not found then
      for _, lenv in pairs(I.libs) do
        if lenv.funcs[name] then found = true; break end
      end
    end
  end
  if not found then
    minus.lastError = "hook '" .. name .. "' not found"
    return nil, minus.lastError
  end
  local args = {}
  for i = 1, select("#", ...) do
    args[i] = toHostValue((select(i, ...)))
  end
  return luaValue(callFunction(I.env, { locals = {} }, name, args))
end

-- minus.link — расшифровка ссылок (доступ хоста только к чтению)
function minus.link(ref)
  local env = I.env or newEnv("program", "PROGRAM")
  local function copyListRO(list)
    local out = {}
    for i = 1, #list do
      local e = list[i]
      if e and (e.t == "table" or e.t == "inst") then out[i] = minus.link(e)
      else out[i] = e end
    end
    return out
  end
  if type(ref) == "string" then
    local lit = ref:match("^minus|(.*)|$")
    if lit then return lit end -- системный литерал защищённого токена
    local tlname = ref:match("^tl%|(.+)|$")
    if tlname then return minus.link({ t = "tl", v = tlname }) end -- ссылка таблицы строкой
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
    local list = getTable(env, nil, ref.v) -- глобал и блоки (блок.имя)
    return list and copyListRO(list) or nil
  end
  if ref.t == "bl" then return minus.link(ref.v) end
  if ref.t == "fl" then
    local f = env.funcs[ref.v]
    return f and { name = ref.v, declBlock = f.declBlock } or nil
  end
  if ref.t == "table" then return copyListRO(ref.v) end
  if ref.t == "inst" then
    local out = {}
    for k, v in pairs(ref.v) do
      if v and (v.t == "table" or v.t == "inst") then out[k] = minus.link(v)
      else out[k] = v end
    end
    return out
  end
  if ref.t == "void" then return nil end
  return ref.v -- text/number/bool/symbol — исходное значение Lua
end

local function currentEnv()
  return I.env or newEnv("program", "PROGRAM")
end

-- Интроспекция 6x2 — формат владельца (ит. 41): список пар {имя, данные};
-- getBlocks — список пар {имя_блока, содержимое}, содержимое — пары
-- (variable, table, function, type). Имена отсортированы; данные —
-- значения Lua (типы хоста, ит. 42), код — текст.
local function sortedKeys(m)
  local ks = {}
  for k in pairs(m) do ks[#ks+1] = k end
  table.sort(ks)
  return ks
end

-- Формат аргумента (ит. 43): есть string-имя — одна сущность (пара {имя,
-- данные}), не string или не найдено — nil; без аргумента — все сущности типа.
function minus.getVariables(name)
  local env = currentEnv()
  if name ~= nil then
    if type(name) ~= "string" or env.vars[name] == nil then return nil end
    return { name, toHost(env.vars[name]) }
  end
  local out = {}
  for _, k in ipairs(sortedKeys(env.vars)) do
    out[#out+1] = { k, toHost(env.vars[k]) }
  end
  return out
end

function minus.getTables(name)
  local env = currentEnv()
  if name ~= nil then
    if type(name) ~= "string" or env.tabs[name] == nil then return nil end
    return { name, toHost(VTab(copyList(env.tabs[name]))) }
  end
  local out = {}
  for _, k in ipairs(sortedKeys(env.tabs)) do
    out[#out+1] = { k, toHost(VTab(copyList(env.tabs[k]))) }
  end
  return out
end

function minus.getFunctions(name)
  local env = currentEnv()
  if name ~= nil then
    if type(name) ~= "string" or env.funcs[name] == nil then return nil end
    return { name, env.funcs[name].src or "" }
  end
  local out = {}
  for _, k in ipairs(sortedKeys(env.funcs)) do
    out[#out+1] = { k, env.funcs[k].src or "" }
  end
  return out
end

local function blockContents(env, name)
  local B = env.blocks[name]
  local contents = {}
  for _, vk in ipairs(sortedKeys(B.vars)) do
    contents[#contents+1] = { vk, toHost(B.vars[vk]) }
  end
  for _, tk in ipairs(sortedKeys(B.tabs)) do
    contents[#contents+1] = { tk, toHost(VTab(copyList(B.tabs[tk]))) }
  end
  for _, fk in ipairs(sortedKeys(B.funcs)) do
    contents[#contents+1] = { fk, B.funcs[fk].src or "" }
  end
  -- типы блока живут в env.types под квалификатором блок.имя (ит. 26)
  local prefix = name .. "."
  local btys = {}
  for tk, td in pairs(env.types) do
    if tk:sub(1, #prefix) == prefix then btys[#btys+1] = tk end
  end
  table.sort(btys)
  for _, tk in ipairs(btys) do
    contents[#contents+1] = { tk:sub(#prefix + 1), bodySrc(env.types[tk].body) }
  end
  return contents
end

function minus.getBlocks(name)
  local env = currentEnv()
  if name ~= nil then
    if type(name) ~= "string" or env.blocks[name] == nil then return nil end
    return { name, blockContents(env, name) } -- {имя_блока, содержимое}
  end
  local out = {}
  for _, bname in ipairs(sortedKeys(env.blocks)) do
    out[#out+1] = { bname, blockContents(env, bname) }
  end
  return out
end

function minus.getTypes(name)
  local env = currentEnv()
  if name ~= nil then
    if type(name) ~= "string" or env.types[name] == nil then return nil end
    return { name, bodySrc(env.types[name].body) }
  end
  local out = {}
  for _, k in ipairs(sortedKeys(env.types)) do
    if not k:find(".", 1, true) then -- квалифицированные блок.тип — в getBlocks
      out[#out+1] = { k, bodySrc(env.types[k].body) }
    end
  end
  return out
end

function minus.getOperations(name)
  local env = currentEnv()
  if name ~= nil then
    if type(name) ~= "string" or env.ops[name] == nil then return nil end
    return { name, bodySrc(env.ops[name]) }
  end
  local out = {}
  for _, k in ipairs(sortedKeys(env.ops)) do
    if not k:find(".", 1, true) then
      out[#out+1] = { k, bodySrc(env.ops[k]) }
    end
  end
  return out
end

function minus.deleteVariables()
  local env = currentEnv()
  local n = 0
  for k in pairs(env.vars) do env.vars[k] = nil; n = n + 1 end
  return n
end

function minus.deleteTables()
  local env = currentEnv()
  local n = 0
  for k in pairs(env.tabs) do env.tabs[k] = nil; n = n + 1 end
  return n
end

function minus.deleteFunctions()
  local env = currentEnv()
  local n = 0
  for k in pairs(env.funcs) do env.funcs[k] = nil; n = n + 1 end
  return n
end

function minus.deleteBlocks()
  local env = currentEnv()
  local n = 0
  for k in pairs(env.blocks) do env.blocks[k] = nil; n = n + 1 end
  return n
end

function minus.deleteTypes()
  local env = currentEnv()
  local n = 0
  for k in pairs(env.types) do env.types[k] = nil; n = n + 1 end
  return n
end

function minus.deleteOperations()
  local env = currentEnv()
  local n = 0
  for k in pairs(env.ops) do env.ops[k] = nil; n = n + 1 end
  return n
end

-- перехват вывода для тестов/встраивания
-- minus.safeArgument: белый список токенов хоста вне пайпов;
-- системный литерал minus|токен| разрешается через minus.link
function minus.safeArgument(list)
  minus._safeArgs = {}
  for _, tok in ipairs(list or {}) do minus._safeArgs[tok] = true end
end

-- Файловое чтение, печать и библиотеки — дело программы-хоста (см. runner.lua):
-- код загружается в ядро через minus.set; write/get/add — команды хост-хуку
-- minus(cmd, args). Ядро работает только с кодом, без io/os.

-- minus как вызываемая таблица: minus(cmd, args, body) -> колбэк хоста
return setmetatable(minus, { __call = function(self, cmd, args, body)
  if type(minus.onHost) == "function" then
    return minus.onHost(cmd, args, body)
  end
  return false
end })
