-- Тест API хоста: резервирование, minusType/minusOperator, hook,
-- manual, ignoreMarker, infinityLimit, minus.link, minus.set/start.
local minus = dofile(arg[1] or "minus.lua")

local fails = 0
local function check(name, cond)
  if cond then print("ok   " .. name)
  else print("FAIL " .. name); fails = fails + 1 end
end

local out = {}
local userHook, readerFn, loaderFn = nil, nil, nil

local function hook(fn) userHook = fn end
local function setReaderFn(fn) readerFn = fn end
local function setLoaderFn(fn) loaderFn = fn end
local function output() return table.concat(out) end
local function run(src)
  out = {}
  local r = minus.start(src)
  return r, output()
end

-- единый диспетчер: write/get/add — команды хосту (ит. 40), остальное — хук теста
local dispatcher
minus.onHost = function(cmd, args, body)
  local c = cmd and cmd[2]
  if c == "write" then
    for _, s in ipairs(args or {}) do out[#out+1] = s end
    return true
  end
  if c == "get" then
    if readerFn then return true, readerFn() end
    return true, nil
  end
  if c == "add" then
    local src2 = loaderFn and loaderFn(args and args[1]) or nil
    if src2 then return true, src2 end
    return false
  end
  if userHook then return userHook(cmd, args, body) end
  return false
end
dispatcher = minus.onHost

-- 1. minusOperator(req): req.operator = {блок, имя}, req.args = {one, two};
--    приоритет ниже co, работает из хоста
minus.minusOperator = function(req)
  local blk, opname = req.operator[1], req.operator[2]
  if opname == "hostMax" then
    return (req.args[1] >= req.args[2]) and req.args[1] or req.args[2]
  end
  return nil
end
local r, o = run([[
_MINUS PROGRAM hostapi1
    cv |m| = |3| _hostMax_ |9|;
    write |m|;
_END_
]])
check("minusOperator", o == "9")

-- co перекрывает minusOperator
r, o = run([[
_MINUS PROGRAM hostapi2
    co |hostMax|;
        return |arg1|;
    end;
    cv |m| = |3| _hostMax_ |9|;
    write |m|;
_END_
]])
check("co выше minusOperator", o == "3")
minus.minusOperator = nil

-- 2. minusType(type, arg): type = {блок, имя_типа}
minus.minusType = function(tinfo, arg)
  if tinfo[2] == "hostPoint" then
    return { x = arg[1] or 0, y = arg[2] or 0 }
  end
  return nil
end
r, o = run([[
_MINUS PROGRAM hostapi3
    cv |p| = hostPoint |4| |5|;
    write p.v|x|;
    write p.v|y|;
_END_
]])
check("minusType", o == "45")

-- createType перекрывает minusType
r, o = run([[
_MINUS PROGRAM hostapi4
    createType |hostPoint|;
        cv |x| = |99|;
    end;
    cv |p| = hostPoint;
    write p.v|x|;
_END_
]])
check("createType выше minusType", o == "99")
minus.minusType = nil

-- 3. Резервирование (массивы строк): cv с зарезервированным именем игнорируется
minus.commands = { "locked" }
r, o = run([[
_MINUS PROGRAM hostapi5
    cv |locked| = |1|;
    write |locked|;
_END_
]])
check("резерв команды (молча)", o == "locked")
minus.commands = {}

-- 4. minus.errors: статическая проверка без выполнения
local errs = minus.errors([[
_MINUS PROGRAM bad
    block |b|;
        cv |x| = |1|;
    end;
    delete bl|b|;
    return |1|;
    if |1| _=_ |1|;
        write |x|;
_END_
]])
local msgs = {}
for _, e in ipairs(errs) do msgs[#msgs+1] = e end
table.sort(msgs)
check("errors: блок b", table.concat(msgs):find("it exists") ~= nil or table.concat(msgs):find("base entity") ~= nil)
check("errors: delete bl|b|", table.concat(msgs):find("cannot be deleted") ~= nil)
check("errors: return", table.concat(msgs):find("return only inside functions") ~= nil)
check("errors: незакрытый if", table.concat(msgs):find("not closed by end;") ~= nil)

-- 5. minus.ignoreMarker: замена #pipe#/#semi# отключена для команды
minus.ignoreMarker["rawWrite"] = false
r, o = run([[
_MINUS PROGRAM hostapi6
    cv |t| = |a #pipe# b|;
    write |t|;
_END_
]])
check("замена маркеров", o == "a|b")

-- 6. minus.onHost: неизвестная команда уходит хосту (cmd = {блок, команда, цель})
local hooked = nil
hook(function(cmd, args, body)
  if cmd[2] == "hostCmd" then hooked = cmd[2]; return true end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi7
    hostCmd |data|;
    write |done|;
_END_
]])
check("hook перехватил", hooked ~= nil and o == "done")

-- 7. minus.manual: каждая команда проходит через колбэк
minus.manual(true)
local seen = {}
hook(function(cmd) seen[#seen+1] = cmd[2]; return false end)
r, o = run([[
_MINUS PROGRAM hostapi8
    hostTick;
    write |x|;
_END_
]])
minus.manual(false)
hook(nil)
check("manual: команды видны хосту", o == "x" and #seen >= 1)

-- 7b. result записывается по ссылке возврата
hook(function(cmd)
  if cmd[2] == "hostGet" then return true, "hostval" end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi7b
    hostGet>v|r|;
    write v|r|;
_END_
]])
check("host result по ссылке", o == "hostval")
hook(nil)

-- 7c. неизвестная команда: приёмник получает void
r, o = run([[
_MINUS PROGRAM hostapi7c
    noCmd>v|z|;
    write v|z|;
_END_
]])
check("неизвестная команда -> void", o == " ")

-- 7d. команда хоста с телом (minus.endCommands): результат по ссылке
minus.endCommands.hostBlock = true
hook(function(cmd, args, body)
  if cmd[2] == "hostBlock" then
    return true, "hostblock-ok"
  end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi7d
    hostBlock>v|r|;
        write |НЕ ДОЛЖНО ПЕЧАТАТЬСЯ|;
    end;
    write v|r|;
_END_
]])
check("endCommands: тело хосту", o == "hostblock-ok")
hook(nil)
minus.endCommands.hostBlock = nil

-- 8. minus.setInfinityLimit ограничивает inf
minus.setInfinityLimit(10)
r, o = run([[
_MINUS PROGRAM hostapi9
    cv |n| = |0|;
    inf;
        set>v|n| = |n| _+_ |1|;
    end;
    write |n|;
_END_
]])
check("infinityLimit", o == "10" or o == "11")
minus.infinityLimit = 100000

-- 9. minus.link: чтение состояния из хоста
r, o = run([[
_MINUS PROGRAM hostapi10
    cv |v| = |7|;
    ct |t| = |1| |2|;
    block |blk|;
        cv |inner| = |ok|;
    end;
_END_
]])
check("link переменная", tostring(minus.link("v")) == "7")
local t = minus.link("t")
check("link таблица", t and #t == 2)
local blk = minus.link("blk")
check("link блок", blk and blk.vars["inner"] ~= nil)

-- 10. minus.set + minus.start без аргумента
minus.set([[_MINUS PROGRAM stored
    write |stored|;
_END_]])
out = {}
local res = minus.start()
check("minus.set/start", output() == "stored")

-- 11. stopProgram: значение доступно хосту
r, o = run([[
_MINUS PROGRAM hostapi11
    stopProgram |code9|;
_END_
]])
check("stopValue хосту", r == "code9")

-- 12. get: чтение — команда хост-хуку (ит. 40)
setReaderFn(function() return "injected-line" end)
r, o = run([[
_MINUS PROGRAM hostapi12
    get>v|line|;
    write |line|;
_END_
]])
check("setReader", o == "injected-line")
setReaderFn(nil)

-- 13. add: библиотеки грузятся из памяти хоста (команда хост-хуку)
setLoaderFn(function(name)
  if name == "memlib" then
    return [[_MINUS LIBRARY memlib
    cv |memVar| = |from-memory|;
    cf |memFn|;
        write |memFn|;
    end;
_END_]]
  end
  return nil
end)
r, o = run([[
_MINUS PROGRAM hostapi13
    add |memlib| |false|;
    memFn |void|;
    add |memlib| |true|;
    write |memVar|;
_END_
]])
check("setLibraryLoader (вызов + глобальное слияние)", o == "memFnfrom-memory")
setLoaderFn(nil)

-- 14. minus.safeArgument: токен белого списка приходит как minus|токен|
minus.safeArgument({ "=" })
local gotArgs
hook(function(cmd, args)
  if cmd[2] == "hostEq" then gotArgs = args; return true end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi14
    hostEq |a|, =;
_END_
]])
check("safeArgument (токен защищён)", gotArgs and gotArgs[2] == "minus|=|")
check("safeArgument (расшифровка link)",
  gotArgs and tostring(minus.link(gotArgs[2])) == "=")
hook(nil)
minus.safeArgument(nil)

-- 15. cty возвращает произвольное значение (а return |true|; — маркер полей)
r, o = run([[
_MINUS PROGRAM hostapi15
    cty |double|;
        return |param| _+_ |param|;
    end;
    cv |s| = double |ab|;
    write v|s|;
_END_
]])
check("cty возвращает значение", o == "abab")

-- 16. Глобальные колбэки хоста: function minusOperator / minusType
_G.minusOperator = function(req)
  if req.operator[2] == "gmax" then
    return (req.args[1] >= req.args[2]) and req.args[1] or req.args[2]
  end
  return nil
end
r, o = run([[
_MINUS PROGRAM hostapi16
    cv |m| = |3| _gmax_ |9|;
    write v|m|;
_END_
]])
check("глобальная minusOperator", o == "9")
_G.minusOperator = nil

_G.minusType = function(tinfo, arg)
  if tinfo[2] == "gpoint" then return { gx = arg[1] or 0 } end
  return nil
end
r, o = run([[
_MINUS PROGRAM hostapi17
    cv |p| = gpoint |5|;
    write p.v|gx|;
_END_
]])
check("глобальная minusType", o == "5")
_G.minusType = nil

-- 17. minus.set с несколькими модулями: LIBRARY + PROGRAM в одном исходнике
minus.set([[_MINUS LIBRARY mlib
    cv |mv| = |libv|;
_END_
_MINUS PROGRAM mprog
    add |mlib|, |true|;
    write |mv|;
_END_
]])
out = {}
minus.start("mprog")
check("minus.set: несколько модулей", output() == "libv")
minus._sources = nil

-- 18. add: библиотека запрашивается у главного хука minus (глобальная форма,
-- модульное поле снято); результат — stopProgram из minus.start
minus.onHost = nil
_G.minus = function(cmd, args)
  if cmd[2] == "add" and args[1] == "hostlib" then
    return true, [[_MINUS LIBRARY hostlib
    cf |hfn|;
        stopProgram |from-host|;
    end;
_END_]]
  end
  return false
end
r = minus.start([[_MINUS PROGRAM hostapi18
    add |hostlib|, |false|;
    hfn |void|;
_END_]])
check("add через колбэк хоста", r == "from-host")
_G.minus = nil
minus.onHost = dispatcher

-- 19. Приёмник >tb|...|: результат хоста дописывается в таблицу
hook(function(cmd)
  if cmd[2] == "hostRow" then return true, "row1" end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi19
    hostRow>tb|rows|;
    write tb|rows|^|1|;
_END_
]])
check("приёмник >tb|", o == "row1")
hook(nil)

-- 21. Транспорт (вердикт владельца): заголовок minusTable + завершающий ;
r, o = run([[
_MINUS PROGRAM hostapi21
    ct |nums| = |1|, |2|, |3|;
    table.del |nums| |2|;
    tableToText>v|packed| tl|nums|;
    write v|packed|;
    write | |;
    textToTable>tb|back| v|packed|;
    write tb|back|^|1|;
    write | |;
    write tb|back|^|2|;
    write | |;
    write tb|back|^|3|;
_END_
]])
check("транспорт: minusTable после delete (со сдвигом)",
  o == "minusTable number|1|, number|3|; 1 3  ")

-- 22. void-ячейка (table.free) в транспорте — void
r, o = run([[
_MINUS PROGRAM hostapi22
    ct |xs| = |a|, |c|;
    table.free |xs| |1|;
    tableToText>v|s| tl|xs|;
    write v|s|;
_END_
]])
check("транспорт: void ячейка = void", o == "minusTable void, symbol|c|;")

-- 23. Контекстные переменные: name/v|name|, fn/v|fn| (канон Т-5, l.name удалена)
r, o = run([[
_MINUS PROGRAM hostapi23
    write v|name|;
    write |;|;
    write v|name|;
    write |;|;
    cf |who|;
        write v|fn|;
        write |;|;
    end;
    who |void|;
_END_
]])
check("контекст: name/v|name|/fn", o == "hostapi23;hostapi23;who;")
r, o = run([[
_MINUS PROGRAM hostapi23b
    write l.name;
    write |;|;
    cv |name| = |shadow|;
    write v|name|;
_END_
]])
check("контекст: l.name -> void, затенение", o == " ;shadow")

-- 24. tb| — каноническая форма (вердикт владельца): tab| вычеркнут
r, o = run([[
_MINUS PROGRAM hostapi24
    ct |nums| = |1|, |2|;
    table.add>tb|nums| |3|;
    cv |n| = |2|;
    write tb|nums|^|3|;
    write |;|;
    write tb|nums|^v|n|;
    write |;|;
    write tb|nums|;
    write |;|;
    tableToText>v|snap| tl|nums|;
    write v|snap|;
_END_
]])
check("tb|: индекс / индекс из переменной / длина",
  o == "3;2;3;minusTable number|1|, number|2|, number|3|;")
hook(function(cmd) if cmd[2] == "hostRow" then return true, "r1" end return false end)
r, o = run([[
_MINUS PROGRAM hostapi24b
    hostRow>tb|rows|;
    write tb|rows|^|1|;
_END_
]])
check("tb| приёмник хоста", o == "r1")
hook(nil)

-- 25. table.delete / table.del — одна команда, удаление со сдвигом (вердикт владельца)
r, o = run([[
_MINUS PROGRAM hostapi25
    ct |xs| = |a|, |b|, |c|, |d|;
    table.delete |xs| |2|;
    write tb|xs|;
    write |;|;
    write tb|xs|^|2|;
    write |;|;
    ct |ys| = |a|, |b|, |c|, |d|;
    table.del |ys| |2|;
    write tb|ys|;
    write |;|;
    write tb|ys|^|2|;
    write |;|;
    write tb|ys|^|4|;
    write |;|;
    table.compress |ys|;
    write tb|ys|;
    write |;|;
    write tb|ys|^|2|;
_END_
]])
check("table.delete / table.del — одна команда со сдвигом", o == "3;c;3;c; ;3;c")

-- 26. P0: function.get возвращает КОД функции; roundtrip function.get -> fft
r, o = run([[
_MINUS PROGRAM hostapi26
    cf |double|;
        return |arg| _+_ |arg|;
    end;
    function.get>v|code| |double|;
    write v|code|;
    write |;|;
    fft |restored| v|code|;
    write function.call |restored| |21|;
_END_
]])
check("function.get: код + roundtrip fft", o == "return |arg| _+_ |arg|;42")

-- 27. table.get (вердикт владельца): элемент по индексу; без индекса — длина
r, o = run([[
_MINUS PROGRAM hostapi27
    ct |xs| = |1|, |2|;
    table.get>v|e| |xs| |2|;
    write v|e|;
    write |;|;
    table.get>v|len| |xs|;
    write v|len|;
    write |;|;
    table.get>v|no| |xs| |5|;
    write v|no|;
_END_
]])
check("table.get: элемент / длина / за границей", o == "2;2; ")

-- 28. P0: vt удалён — формы невалидны, рантайм молчит
r, o = run([[
_MINUS PROGRAM hostapi28
    cv |m| = vt;
    write v|m|;
    write |;|;
    table.addVariable vt|m|, |k|, |v|;
    write |ok|;
_END_
]])
check("vt удалён (молча)", o == "vt;ok")

-- 29. Вложенность таблиц запрещена: table.add таблицы в таблицу даёт void
r, o = run([[
_MINUS PROGRAM hostapi29
    ct |inner| = |1|;
    ct |outer| = |x|;
    table.add>tb|outer| tl|inner|;
    write tb|outer|;
    write |;|;
    write tb|outer|^|2|;
_END_
]])
check("вложенность запрещена (void)", o == "2; ")

-- 30. void в арифметике = 0 (вердикт владельца); деление на 0 = 0
r, o = run([[
_MINUS PROGRAM hostapi30
    cv |empty|;
    cv |a| = v|empty| _+_ |5|;
    write v|a|;
    write |;|;
    cv |b2| = v|empty| _-_ |5|;
    write v|b2|;
    write |;|;
    cv |c| = v|empty| _*_ |5|;
    write v|c|;
    write |;|;
    cv |d| = |5| _/_ |0|;
    write v|d|;
    write |;|;
    cv |e| = v|empty| _+_ |текст|;
    write v|e|;
_END_
]])
check("void-арифметика = 0, деление на 0 = 0, void в склейке = пробел", o == "5;-5;0;0; текст")

-- 31. type для экземпляра cty — имя пользовательского типа (vt из слоя значений вычищен)
r, o = run([[
_MINUS PROGRAM hostapi31
    cty |point|;
        cv |x| = |1|;
        return |true|;
    end;
    cv |p| = point;
    type>v|t| |p|;
    write v|t|;
    write |;|;
    write p.v|x|;
    write |;|;
    type>v|t2| |5|;
    write v|t2|;
_END_
]])
check("type: имя пользовательского типа", o == "point;1;number")

-- 32. Канон локальности: l. вне блока — void/молча; l. внутри блока — поле блока
r, o = run([[
_MINUS PROGRAM hostapi32
    l.cv |h| = |H|;
    write l.v|h|;
    write |;|;
    cf |infn|;
        l.cv |q| = |Q|;
        return l.v|q|;
    end;
    write function.call |infn| |void|;
    write |;|;
    block |blk|;
        l.cv |w| = |W|;
    end;
    write blk.v|w|;
    write |;|;
    write blk.v|g|;
_END_
]])
check("l. вне блока -> void/молча, в теле cf — локаль вызова, внутри блока — поле блока", o == " ;Q;W; ")

-- 33. tb|arg|^|i| — аргументы в функциях и операциях
hook(function(cmd) return false end)
r, o = run([[
_MINUS PROGRAM hostapi33
    cf |second|;
        write tb|arg|^|2|;
    end;
    second |a|, |c|;
    write |;|;
    co |sum|;
        return tb|arg|^|1| _+_ tb|arg|^|2|;
    end;
    cv |s| = |3| _sum_ |4|;
    write v|s|;
_END_
]])
check("tb|arg|^|i| в cf и co", o == "c;7")
hook(nil)

-- 34. Автопарсер (вердикт владельца): >tb| без индекса + маркер minusTable...;
hook(function(cmd)
  if cmd[2] == "hostPack" then return true, "minusTable number|1|, number|2|;" end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi34
    hostPack>tb|p|;
    write tb|p|^|2|;
    write |;|;
    write tb|p|;
_END_
]])
check("автопарсер: маркер + ; разбирается", o == "2;2")

-- без ; — остаётся text
hook(function(cmd)
  if cmd[2] == "hostPack" then return true, "minusTable number|1|, number|2|" end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi34b
    hostPack>tb|p|;
    write tb|p|^|1|;
    write |;|;
    write tb|p|;
_END_
]])
check("автопарсер: без ; — text", o == "minusTable number|1|, number|2|;1")

-- приёмник >v| не разбирается
hook(function(cmd)
  if cmd[2] == "hostPack" then return true, "minusTable number|1|, number|2|;" end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi34c
    hostPack>v|z|;
    write v|z|;
_END_
]])
check("автопарсер: >v| не разбирается", o == "minusTable number|1|, number|2|;")

-- приёмник с индексом не разбирается
r, o = run([[
_MINUS PROGRAM hostapi34d
    hostPack>tb|p|^|1|;
    write tb|p|^|1|;
_END_
]])
check("автопарсер: с индексом не разбирается", o == "minusTable number|1|, number|2|;")
hook(nil)

-- 35. textToTable: те же условия — без маркера или без ; таблица пуста
r, o = run([[
_MINUS PROGRAM hostapi35
    cv |s| = |minusTable|;
    cv |s2| = v|s| _+_ | number|1||;
    textToTable>tb|t| v|s2|;
    write tb|t|;
_END_
]])
check("textToTable без ; — пусто", o == "0")

-- 36. Roundtrip: tableToText -> приёмник-таблица через автопарсер
hook(function(cmd)
  if cmd[2] == "echo" then return true, minus.link("s") end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi36
    ct |t| = |1|, |2|;
    tableToText>v|s| tl|t|;
    echo>tb|back| v|s|;
    write tb|back|^|2|;
    write |;|;
    textToTable>tb|expl| v|s|;
    write tb|expl|^|1|;
_END_
]])
check("roundtrip tableToText -> автопарсер / textToTable", o == "2;1")
hook(nil)

-- 37. Авторазрешение ссылки (вердикт владельца): tl|исток| в приёмник-таблицу
-- без индекса — элементы источника дописываются, без текстового roundtrip
hook(function(cmd)
  if cmd[2] == "hostTab" then return true, { t = "tl", v = "src" } end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi37
    ct |src| = |1|, |2|;
    hostTab>tb|dst|;
    write tb|dst|;
    write |;|;
    write tb|dst|^|2|;
_END_
]])
check("авторазрешение ссылки в приёмник-таблицу", o == "2;2")

-- блок: имя источника с квалификатором блок.имя
hook(function(cmd)
  if cmd[2] == "hostTab" then return true, { t = "tl", v = "blk.inner" } end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi37b
    block |blk|;
        ct |inner| = |a|, |b|;
    end;
    hostTab>tb|dst|;
    write tb|dst|^|1|;
    write |;|;
    write tb|dst|;
_END_
]])
check("авторазрешение: блок.имя", o == "a;2")

-- неразрешившаяся ссылка: закон void (один void-элемент)
r, o = run([[
_MINUS PROGRAM hostapi37c
    hostTab>tb|dst|;
    write tb|dst|;
    write |;|;
    write tb|dst|^|1|;
_END_
]])
check("авторазрешение: нет источника -> void", o == "1; ")

-- приёмник с индексом не разрешается (значение пишется как есть)
hook(function(cmd)
  if cmd[2] == "hostTab" then return true, { t = "tl", v = "src" } end
  return false
end)
r, o = run([[
_MINUS PROGRAM hostapi37d
    ct |src| = |1|;
    hostTab>tb|dst|^|1|;
    write tb|dst|^|1|;
_END_
]])
check("авторазрешение: с индексом не разбирается", o == "tl|src|")
hook(nil)

-- 38. minus.link строковой формы: tl|имя| и tl|блок.имя| — копия только для чтения
r = run([[
_MINUS PROGRAM hostapi38
    ct |t| = |7|;
    block |blk|;
        ct |bt| = |9|;
    end;
_END_
]])
local lt = minus.link("tl|t|")
check("link tl-строка", type(lt) == "table" and lt[1] and tostring(lt[1].v) == "7")
local lbt = minus.link("tl|blk.bt|")
check("link tl-строка блок", type(lbt) == "table" and lbt[1] and tostring(lbt[1].v) == "9")
check("link tl-строка нет таблицы", minus.link("tl|nosuch|") == nil)

-- 39. Двухслотовый вызов типов (вердикт владельца): имя|data|^|argument| —
-- литеральный слот data + динамический слот argument, как индексация таблиц
r, o = run([[
_MINUS PROGRAM hostapi39
    cty |sum2|;
        return |param| _+_ |arg|;
    end;
    cv |s| = sum2|3|^|4|;
    write v|s|;
    write |;|;
    write sum2|3|^|4|;
    write |;|;
    cv |i| = |5|;
    cv |s2| = sum2|3|^v|i|;
    write v|s2|;
_END_
]])
check("двухслотовый вызов cty (литера + динамика)", o == "7;7;8")

-- цепочка из ^ не продолжается: третий слот — индексация результата, не аргумент
r, o = run([[
_MINUS PROGRAM hostapi39x
    cty |sum2|;
        return |param| _+_ |arg|;
    end;
    cv |s3| = sum2|3|^|4|^|5|;
    write v|s3|;
_END_
]])
check("цепочка ^ у типа не продолжается", o == " ")

-- экземпляр через двухслотовую форму: return |true| -> поля
r, o = run([[
_MINUS PROGRAM hostapi39b
    cty |pt|;
        cv |x| = |param|;
        cv |y| = |arg|;
        return |true|;
    end;
    cv |p| = pt|7|^|9|;
    write p.v|x|;
    write p.v|y|;
_END_
]])
check("двухслотовый вызов: экземпляр с полями", o == "79")

-- minusType: tinfo = {блок, тип}, arg = {data, argument}
minus.minusType = function(tinfo, arg)
  if tinfo[2] == "hpt" then return { hx = arg[1], hy = arg[2] } end
  return nil
end
r, o = run([[
_MINUS PROGRAM hostapi39c
    cv |p| = hpt|4|^|5|;
    write p.v|hx|;
    write p.v|hy|;
_END_
]])
check("minusType: двухслотовый вызов", o == "45")
minus.minusType = nil

-- запятая-форма вызова типа: слоты собираются в список (param, arg)
r, o = run([[
_MINUS PROGRAM hostapi39d
    cty |pt2|;
        cv |x| = |param|;
        cv |y| = |arg|;
        return |true|;
    end;
    cv |p| = pt2 |1|, |2|;
    write p.v|x|;
    write p.v|y|;
_END_
]])
check("запятая-форма cty: param и arg", o == "12")

-- голый вызов типа как команда: тело исполняется, результат отбрасывается
r, o = run([[
_MINUS PROGRAM hostapi39e
    cty |printer|;
        write |param|;
        write |arg|;
    end;
    printer|data|^|text|;
_END_
]])
check("голый вызов типа как команда", o == "datatext")

-- голый вызов: динамический слот из переменной, return |true| -> экземпляр отброшен
r, o = run([[
_MINUS PROGRAM hostapi39f
    cty |side|;
        cv |z| = |arg|;
        write v|z|;
        return |true|;
    end;
    cv |w| = |9|;
    side|data|^v|w|;
_END_
]])
check("голый вызов: динамика и отброшенный экземпляр", o == "9")

-- резервы перестроены (вердикт владельца): тип может называться type
r, o = run([[
_MINUS PROGRAM hostapi39g
    cty |type|;
        write |param|;
        write |arg|;
    end;
    type|data|^|text|;
    type>v|d| |5|;
    write v|d|;
_END_
]])
check("тип с именем type: голый вызов, type> жив", o == "datatextnumber")

-- команда может называться local
r, o = run([[
_MINUS PROGRAM hostapi39h
    cf |local|;
        write |cmd-local|;
    end;
    local;
_END_
]])
check("команда с именем local", o == "cmd-local")

-- блок local/l запрещён
local errs2 = minus.errors([[
_MINUS PROGRAM badblk
    block |local|;
    end;
    block |l|;
    end;
_END_
]])
check("блок local/l запрещён (errors)", table.concat(errs2):find("block name reserved") ~= nil)

-- textToTable уважает резервирование хоста (баг из ревью: писал в env.tabs напрямую)
minus.tables = { reserved = true }
r, o = run([[
_MINUS PROGRAM hostapi39i
    textToTable>tb|reserved| v|void|;
    textToTable>tb|free| |minusTable number|1|;|;
_END_
]])
local tabsAfter = minus.getTables()
local hasReserved, hasFree = false, false
for _, pair in ipairs(tabsAfter) do
  if pair[1] == "reserved" then hasReserved = true end
  if pair[1] == "free" then hasFree = true end
end
check("textToTable: имя хост-таблицы не затеняется", not hasReserved and hasFree)
minus.tables = {}

-- function.get отдаёт код функций изолированной библиотеки
setLoaderFn(function(name)
  if name == "isolib" then
    return [[_MINUS LIBRARY isolib
    cf |isofn|;
        return |ok|;
    end;
_END_]]
  end
  return nil
end)
r, o = run([[
_MINUS PROGRAM hostapi39j
    add |isolib| |false|;
    function.get>v|code| |isofn|;
    write v|code|;
_END_
]])
setLoaderFn(nil)
check("function.get: код функции изолированной библиотеки", (o or ""):find("return") ~= nil)

-- void в склейке = пробел (вердикт владельца): void _+_ t|abc| = " abc"
r, o = run([[
_MINUS PROGRAM hostapi39k
    cv |a| = void _+_ t|abc|;
    write |[|;
    write v|a|;
    write |]|;
    write | |;
    cv |c2| = t|abc| _+_ void;
    write |[|;
    write v|c2|;
    write |]|;
_END_
]])
check("void в склейке = пробел", o == "[ abc] [abc ]")

-- типизированные литералы (канон 2.11): t| n| b| s| в выражениях
r, o = run([[
_MINUS PROGRAM hostapi39l
    cv |a| = n|5|;
    cv |b2| = t|abc|;
    cv |c| = b|true|;
    cv |d| = s|x|;
    write v|a|;
    write v|b2|;
    write v|c|;
    write |<|;
    write v|d|;
    write |>|;
    write | |;
    cv |bad| = n|xyz|;
    type>v|bt| v|bad|;
    write v|bt|;
_END_
]])
check("типизированные литералы t| n| b| s|", o == "5abctrue<x> void")

-- изоляция библиотек (канон 2.9): функции видны, данные — нет
setLoaderFn(function(name)
  if name == "iso3" then
    return [[_MINUS LIBRARY iso3
    cv |counter| = |0|;
    cf |bump|;
        set>v|counter| = v|counter| _+_ |1|;
        return v|counter|;
    end;
_END_]]
  end
  return nil
end)
r, o = run([[
_MINUS PROGRAM hostapi39m
    add |iso3| |false|;
    write function.call |bump|;
    write function.call |bump|;
    write |[|;
    variable.get>v|c| |counter|;
    write v|c|;
    write |]|;
    add |iso3| |false|;
    write function.call |bump|;
    add |iso3| |true|;
    write |[|;
    write |counter|;
    write |]|;
_END_
]])
setLoaderFn(nil)
check("изоляция: функции видны, данные скрыты, состояние живёт, add идемпотентен",
      o == "12[ ]3[0]")

-- изоляция: операции/типы/блоки изолированной библиотеки не видны до глобального add
setLoaderFn(function(name)
  if name == "iso4" then
    return [[_MINUS LIBRARY iso4
    ct |priv| = |1|;
    co |pop|;
        return |arg1| _+_ |arg2|;
    end;
    cty |ptype|;
        cv |f| = |1|;
        return |true|;
    end;
    block |pblk|;
        cv |x| = |9|;
    end;
_END_]]
  end
  return nil
end)
r, o = run([[
_MINUS PROGRAM hostapi39n
    add |iso4| |false|;
    cv |s1| = |1| _pop_ |2|;
    write |[|;
    write v|s1|;
    write |]|;
    cv |p| = ptype;
    write |[|;
    write v|p|;
    write |]|;
    write |[|;
    write pblk.v|x|;
    write |]|;
    write | |;
    add |iso4| |true|;
    cv |s2| = |3| _pop_ |4|;
    write |[|;
    write v|s2|;
    write |]|;
    cv |p2| = ptype;
    write |[|;
    write p2.v|f|;
    write |]|;
    write |[|;
    write pblk.v|x|;
    write |]|;
_END_
]])
setLoaderFn(nil)
check("изоляция: co/cty/block скрыты до глобального add", o == "[ ][ptype][ ] [7][1][9]")

-- 20. Лимит глубины рекурсии для co (раньше считался только в cf)
minus.setDepthLimit(50)
r, o = run([[
_MINUS PROGRAM hostapi20
    co |rec|;
        return |arg1| _rec_ |arg2|;
    end;
    cv |x| = |1| _rec_ |1|;
    write |x|;
_END_
]])
check("лимит глубины co (void, без падения)", o == " ")
minus.setDepthLimit(5000)

-- 39o. Блоки (канон 2.7): cv/ct/cf — поля блока; чтение, вызов, function.get
r, o = run([[
_MINUS PROGRAM hostapi39o
    block |cfg|;
        cv |x| = |42|;
        ct |list| = |a|, |b2|;
        cf |hello|;
            return |hi-| _+_ b.v|x|;
        end;
    end;
    write |[|; write cfg.v|x|; write |]|;
    write | |;
    write |[|; write cfg.tb|list|; write |]|;
    write | |;
    write |[|; write cfg.tb|list|^|1|; write |]|;
    write | |;
    write |[|; write function.call |cfg.hello| |void|; write |]|;
    write | |;
    cfg.hello;
    write |[|; write |called|; write |]|;
    write | |;
    function.get>v|code| |cfg.hello|;
    write |[|; write v|code|; write |]|;
_END_
]])
check("блоки: cv/ct/cf — поля блока, чтение и вызовы",
  o == "[42] [{a b2}] [a] [hi-42] [called] [return |hi-| _+_ b.v|x|]")

-- 39p. Локальность l.: внутри блока — поле блока; вне блока — void/молча
r, o = run([[
_MINUS PROGRAM hostapi39p
    block |w|;
        l.cv |y| = |7|;
        l.ct |lt| = |q|;
    end;
    write |[|; write w.v|y|; write |]|;
    write | |;
    write |[|; write w.tb|lt|; write |]|;
    write | |;
    l.cv |z| = |5|;
    variable.get>v|z| |z|;
    write |[|; write v|z|; write |]|;
    write | |;
    block |b|; cv |q| = |1|; end;
    write |[|; write |nb|; write |]|;
_END_
]])
check("l. внутри блока — поле блока, вне блока — void, block |b| запрещён",
  o == "[7] [{q}] [ ] [nb]")

-- 39q. Повторное объявление блока игнорируется; delete bl|имя| удаляет
r, o = run([[
_MINUS PROGRAM hostapi39q
    block |cfg|;
        cv |x| = |1|;
    end;
    block |cfg|;
        cv |x| = |2|;
    end;
    write |[|; write cfg.v|x|; write |]|;
    write | |;
    delete bl|cfg|;
    write |[|; write cfg.v|x|; write |]|;
_END_
]])
check("повторный block игнор; delete bl|имя|", o == "[1] [ ]")

-- 39r. Самоидентификация: fn/bn/tyn/on в своём контексте; вне — void; затенение
r, o = run([[
_MINUS PROGRAM hostapi39r
    block |cfg|;
        cf |who|;
            write v|fn|;
            write | / |;
            write v|bn|;
        end;
    end;
    function.call |cfg.who| |void|;
    write | |;
    write |[|; write v|fn|; write v|bn|; write |]|;
    write | |;
    cty |pt|;
        write v|tyn|;
        return |true|;
    end;
    cv |p| = pt;
    write | |;
    co |mx|;
        write v|on|;
        return |arg1|;
    end;
    cv |r| = |7| _mx_ |9|;
    write | |;
    write |[|; write |vn|; write |tn|; write |]|;
    write | |;
    write |[|; write v|name|; write |]|;
    write | |;
    cf |id2|;
        return v|fn|;
    end;
    write |[|; write function.call |id2| |void|; write |]|;
    write | |;
    cv |fn| = |shadow|;
    write |[|; write v|fn|; write |]|;
_END_
]])
check("самоидентификация по адресу: v|fn|/v|bn|/v|tyn|/v|on|/v|name|; вне — void",
  o == "cfg.who / cfg [  ] pt mx [  ] [hostapi39r] [id2] [shadow]")

-- 39s. Локальность: cv в телах cf/co — глобал; в блоке — поле блока; cty — один раз
r, o = run([[
_MINUS PROGRAM hostapi39s
    cty |pt|;
        cv |f| = |field|;
        return |true|;
    end;
    cv |p| = pt|d|^|t|;
    write |[|; write p.v|f|; write |]|;
    write | |;
    cf |mk|;
        cv |g1| = |fromfn|;
    end;
    function.call |mk| |void|;
    write |[|; write v|g1|; write |]|;
    write | |;
    co |mkop|;
        cv |g2| = |fromop|;
        return |arg1|;
    end;
    cv |r| = |1| _mkop_ |2|;
    write |[|; write v|g2|; write |]|;
    write | |;
    block |bb|;
        cf |fill|;
            cv |v2| = |inblk|;
            l.cv |v3| = |lblk|;
        end;
    end;
    function.call |bb.fill| |void|;
    write |[|; write v|v2|; write |]|;
    write | |;
    write |[|; write bb.v|v2|; write |]|;
    write | |;
    write |[|; write bb.v|v3|; write |]|;
_END_
]])
check("локальность: cv в cf/co — глобал, cty-поле, l.cv — поле блока, cty-тело один раз",
  o == "[field] [fromfn] [fromop] [inblk] [ ] [lblk]")

-- 39t. vn/tn (вердикт владельца): vn в пределах cv/set, tn в пределах ct
r, o = run([[
_MINUS PROGRAM hostapi39t
    cv |x| = v|vn|;
    write |[|; write v|x|; write |]|;
    write | |;
    cv |y| = v|vn| _+_ |1|;
    write |[|; write v|y|; write |]|;
    write | |;
    set>v|y| = v|vn|;
    write |[|; write v|y|; write |]|;
    write | |;
    ct |list| = |tn|, |a|;
    write |[|; write tb|list|^|1|; write tb|list|^|2|; write |]|;
    write | |;
    write |[|; write |vn|; write | |; write tn; write |]|;
    write | |;
    cty |pt|;
        write |vn=|; write v|vn|; write |,tyn=|; write v|tyn|;
        return |true|;
    end;
    cv |p| = pt;
    write | |;
    cv |tn| = |shadow|;
    ct |l2| = |tn|;
    write |[|; write tb|l2|^|1|; write |]|;
_END_
]])
check("vn/tn — переменные: v|vn| в cv/set, |tn| в ct, наследование, затенение",
  o == "[x] [y1] [y] [lista] [  tn] vn=p,tyn=pt [shadow]")

-- 39u. Table-команды, control и удаление (в т.ч. точечные имена в блоках)
r, o = run([[
_MINUS PROGRAM hostapi39u
    ct |t| = |a|, |b|, |c|;
    table.add |t| |d|;
    write tb|t|;
    write | |;
    table.add |t| tl|t|;
    write tb|t|;
    write | |;
    table.del |t| |2|;
    write tb|t|;
    write | |;
    table.compress |t|;
    write tb|t|;
    write | |;
    table.free |t| |1|;
    write tb|t|;
    write | |;
    table.delete |t| |1|;
    table.get>v|e| |t| |1|;
    write |[|; write v|e|; write |]|;
    write | |;
    table.get>v|n| |t|;
    write v|n|;
    write | |;
    block |cfg|;
        cv |x| = |1|;
        ct |list| = |a|;
    end;
    table.add>tb|cfg.list| |c|;
    delete tl|cfg.list|;
    write |[|; write cfg.tb|list|; write |]|;
    write | |;
    delete vl|cfg.x|;
    write |[|; write cfg.v|x|; write |]|;
    write | |;
    cv |a1| = |1|;
    control |a1| |b2|;
    set>v|b2| = |2|;
    write v|a1|;
    write | |;
    cv |c3| = |0|;
    variable.control |b2| |c3|;
    set>v|c3| = |3|;
    write v|a1|;
    write | |;
    delete vl|a1|;
    set>v|b2| = |9|;
    write |[|; write v|b2|; write |]|;
    write | |;
    ct |tt| = |x|;
    table.control |tt| |uu|;
    table.add>tb|uu| |y|;
    write tb|tt|;
_END_
]])
check("table: add(обе формы)/del/delete/free/compress/get, delete в блоках, control-близнецы",
  o == "4 5 4 3 3 [c] 2 [ ] [ ] 2 3 [9] 2")

-- 39v. Функции и блоки: аргументы, fft-roundtrip, рекурсия, лексика блока
r, o = run([[
_MINUS PROGRAM hostapi39v
    cf |add2|;
        return |arg1| _+_ |arg2|;
    end;
    write function.call |add2| |1| |2|;
    write | |;
    function.get>v|src| |add2|;
    fft |add3| v|src|;
    write function.call |add3| |7|, |1|;
    write | |;
    cf |fact|;
        if |arg1| _<=_ |1|;
            return |1|;
        end;
        set>v|m| = |arg1| _-_ |1|;
        return |arg1| _*_ function.call |fact| |m|;
    end;
    write function.call |fact| |5|;
    write | |;
    block |cfg|;
        cf |hello|;
            write |CALLED|;
        end;
        cf |caller|;
            hello;
            b.hello;
        end;
    end;
    write function.call |cfg.caller| |void|;
    write | |;
    cf |mkblk|;
        block |inner|;
            cv |v9| = |77|;
        end;
    end;
    function.call |mkblk| |void|;
    write |[|; write inner.v|v9|; write |]|;
    write | |;
    block |bty|;
        cty |pt|;
            cv |f| = |ok|;
            return |true|;
        end;
    end;
    cv |p| = bty.pt;
    write |[|; write p.v|f|; write |]|;
_END_
]])
check("функции: вызов/fft-roundtrip/рекурсия; блок: голый и b. вызов соседа, блок в функции, cty в блоке",
  o == "3 8 120 CALLEDCALLED  [77] [ok]")

do
  local _, o = run([[_MINUS PROGRAM t
toshare>tb|r| |:|, |this:text|;
write tb|r|^|1|; write |.|; write tb|r|^|2|;
write |;|;
toshare>v|t| |:|, |this:text|;
write v|t|;
write |;|;
toshare>tb|s| |,|, |a,b,c|;
write tb|s|^|2|;
write |;|;
toshare>tb|n| |-|, |abc|;
write tb|n|^|1|;
write |;|;
cv |d| = |:|;
toshare>tb|w| v|d|, |x:y|;
write tb|w|^|2|;
write |;|;
toshare>tb|e| ||, |abc|;
write tb|e|; write |E|;
_END_
]])
  check("toshare: транспорт minusTable; >tb| — куски в таблицу, >v| — текст; нет разделителя/делитель из переменной/пустой",
    o == "this.text;minusTable text|this|, text|text|;;b;abc;y;0E")
end

do
  local _, o = run([[_MINUS PROGRAM t
len>v|n| |Hello|;
write v|n|; write |;|;
len>v|c| |Привет|;
write v|c|; write |;|;
cv |s| = |мир|;
len>v|m| v|s|;
write v|m|; write |;|;
len>v|e| ||;
write v|e|; write |;|;
len>tb|t| |ab|;
write tb|t|^|1|;
_END_
]])
  check("len: размер текста в символах (UTF-8), переменная/пустой/приёмник-таблица",
    o == "5;6;3;0;2")
end

-- «мощь Minus» (вердикт владельца): cty-обёртка вызывает функцию по имени из arg,
-- l.-локали вызова, function.call с приёмником и именем-выражением
setReaderFn(function() return "hello" end)
r, o = run([[_MINUS PROGRAM hostapi26
    cty |func|;
        l.cv |answer|;
        function.call>l.v|answer| v|param|, v|arg|;
        return l.v|answer|;
    end;
    cf |function|;
        l.cv |answer|;
        write tb|arg|^|1|;
        get>l.v|answer|;
        return l.v|answer|;
    end;
    write func|function|^|text|;
_END_]])
check("мощь Minus: cty вызывает функцию из arg, l.-локали вызова, function.call>l.v|, имя-выражение",
  o == "texthello")
setReaderFn(nil)

-- function.call с приёмником-переменной и таблицей
r, o = run([[_MINUS PROGRAM hostapi26b
    cf |add|;
        return tb|arg|^|1| _+_ tb|arg|^|2|;
    end;
    function.call>v|r| |add|, |2|, |3|;
    write v|r|;
    write |;|;
    function.call>tb|t| |add|, |4|, |5|;
    write tb|t|^|1|;
_END_
]])
check("function.call: приёмники >v| и >tb|, перезапись и append", o == "5;9")

-- символьные запреты имён (вердикт владельца): блок без точки, функция без '>', операция без '_'
do
  local errs = minus.errors([[_MINUS PROGRAM nmerrs
block |a.b|;
end;
cf |f>x|;
end;
co |a_b|;
end;
_END_]])
  local dots, gt, us = 0, 0, 0
  for _, m in ipairs(errs) do
    if m:find("block name contains dot", 1, true) then dots = dots + 1 end
    if m:find("function name contains", 1, true) then gt = gt + 1 end
    if m:find("operation name contains", 1, true) then us = us + 1 end
  end
  check("запреты имён: errors сообщает точку в блоке, '>' в функции, '_' в операции",
    dots == 1 and gt == 1 and us == 1)
  local ok = minus.errors([[_MINUS PROGRAM nmok
block |ab|;
    cv |x| = |1|;
end;
cf |fx|;
    return |1|;
end;
co |sum|;
    return tb|arg|^|1| _+_ tb|arg|^|2|;
end;
_END_]])
  check("запреты имён: корректные имена — ни одной ошибки", #ok == 0)
end

r, o = run([[_MINUS PROGRAM nmrt
block |a.b|;
    cv |x| = |1|;
end;
write a.b.v|x|;
write |;|;
cf |f>x|;
    return |R|;
end;
write function.call |f>x|;
_END_]])
check("запреты имён: runtime молча игнорирует объявление (блок и функция не созданы)", o == " ; ")

-- добавление в блок по имени через точку (вердикт владельца): cv/ct/cf/co/cty |блок.имя|
r, o = run([[_MINUS PROGRAM blockdot
    block |bk|;
    end;
    cv |bk.a| = |1|;
    cv |bk.b|;
    ct |bk.t| = |x|;
    cf |bk.f|;
        return |F|;
    end;
    co |bk.op|;
        return tb|arg|^|1| _+_ tb|arg|^|2|;
    end;
    cty |bk.ty|;
        cv |fld| = |ok|;
    end;
    set>v|bk.a| = |9|;
    table.add>tb|bk.t| |y|;
    write bk.v|a|; write |;|;
    write bk.v|b|; write |;|;
    write bk.tb|t|; write |;|;
    write function.call |bk.f|; write |;|;
    cv |s| = |1| _bk.op_ |2|;
    write v|s|; write |;|;
    cv |p| = bk.ty|d|;
    write p.v|fld|;
_END_]])
check("добавление в блок через точку: cv/ct/cf/co/cty, set, table.add, чтение (v|блок.имя| и блок.v|)",
  o == "9; ;{x y};F;3;ok")

r, o = run([[_MINUS PROGRAM blockdot2
    block |bk|;
    end;
    cf |put|;
        cv |bk.fromfn| = |Z|;
        return |done|;
    end;
    write function.call |put|;
    write |;|;
    write bk.v|fromfn|;
_END_]])
check("добавление в блок через точку из тела функции", o == "done;Z")

-- операции в блоках (вердикт владельца): v|json|_json.add_v|data|
r, o = run([[_MINUS PROGRAM blkop
    block |json|;
        co |add|;
            return tb|arg|^|1| _+_ tb|arg|^|2|;
        end;
        cf |wrap|;
            return |1| _add_ |2|;
        end;
    end;
    cv |json| = |10|;
    cv |data| = |5|;
    cv |r| = v|json| _json.add_v|data|;
    write v|r|; write |;|;
    write function.call |json.wrap|; write |;|;
    cf |outer|;
        return |1| _add_ |2|;
    end;
    write function.call |outer|; write |;|;
    cv |x| = |1| _add_ |2|;
    write v|x|;
_END_]])
check("операции в блоках: _блок.имя_ снаружи, голое имя внутри (лексич. сосед), снаружи — void",
  o == "15;3; ; ")

-- контракт minusOperator: operator = {блок, имя}, args = {one, two}
do
  local seen = {}
  minus.minusOperator = function(req)
    seen[#seen+1] = tostring(req.operator[1]) .. "/" .. tostring(req.operator[2])
    if req.operator[2] == "ping" then return "pong" end
    return nil
  end
  local _, o = run([[_MINUS PROGRAM hostreq
    block |net|;
        co |local| ;
            return |blk|;
        end;
    end;
    cv |r| = |1| _net.local_ |2|;
    write v|r|;
    write |;|;
    cv |s| = |1| _ping_ |2|;
    write v|s|;
_END_]])
  check("minusOperator: req.operator = {блок, имя} (глобальная оп — блок nil)",
    o == "blk;pong" and seen[1] == "nil/ping")
  minus.minusOperator = nil
end

-- minus.call: хост вызывает функции программы (хуки); проверка существования обязательна
do
  local v1, e1, v2, v3, e3
  hook(function(cmd)
    if cmd[2] == "hostCall" then
      v1, e1 = minus.call("хук", "x")
      v2 = minus.call("блок.внутр")
      v3, e3 = minus.call("нетТакой")
      return true
    end
    return false
  end)
  r, o = run([[
_MINUS PROGRAM hostapi34
    block |блок|;
        cf |внутр|;
            return |inside|;
        end;
    end;
    cf |хук|;
        return |arg| _+_ |!|;
    end;
    hostCall;
    write function.call |блок.внутр| |void|;
_END_]])
  check("minus.call: хуки программы из хоста (кириллица в блок.имя)",
    v1 == "x!" and e1 == nil and v2 == "inside"
    and v3 == nil and e3 == "hook 'нетТакой' not found" and o == "inside")
  hook(nil)
end

-- хук неизвестных команд: cf |unknown| — ядро вызывает его сам;
-- tb|arg|^|1| — имя команды, tb|arg|^|2|..^|N| — аргументы (плоско)
r, o = run([[
_MINUS PROGRAM hostapi35
    cf |unknown|;
        write |Unknown command: |_+_tb|arg|^|1|;
        write |[|; write tb|arg|^|2|; write |,|; write tb|arg|^|3|; write |]|;
        return |handled|;
    end;
    mycmd |a|, |c|;
    write |;|;
    noCmd>r|res|;
    write v|res|;
_END_]])
check("хук unknown: неизвестные команды обрабатывает программа",
  o == "Unknown command: mycmd[a,c];Unknown command: noCmd[ , ]handled")

-- хуков нет — прежний закон: неизвестная команда молча, void в приёмник
r, o = run([[
_MINUS PROGRAM hostapi36
    noCmd>v|z|;
    write v|z|;
_END_]])
check("хуков нет: неизвестная команда -> void", o == " ")

-- param: первый слот типа прописан программистом и не изменяется кодом
r, o = run([[
_MINUS PROGRAM hostapi37
    cty |pt|;
        cv |x| = |param|;
        set>v|param| = |hack|;
        cv |y| = |arg|;
        return |true|;
    end;
    cv |p| = pt|7|^|9|;
    write p.v|x|;
    write p.v|y|;
_END_]])
check("param типа: первый слот, кодом не изменяется", o == "79")

-- 41. Интроспекция 6x2 — формат владельца: список пар {имя, данные}
r, o = run([[
_MINUS PROGRAM hostapi41
    block |blk|;
        cv |inner| = |v1|;
        ct |itab| = |a|, |b|;
        cf |ifn|;
            return |code-ifn|;
        end;
        cty |ity|;
            return |true|;
        end;
    end;
    cv |vx| = |7|;
    ct |tx| = |d1|;
    cf |fx|;
        return |code-fx|;
    end;
    cty |tyx|;
        cv |f| = |1|;
        return |true|;
    end;
    co |ox|;
        return |arg1| _+_ |arg2|;
    end;
_END_
]])
local vs, ts, fs, bs, tys, ops2 =
  minus.getVariables(), minus.getTables(), minus.getFunctions(),
  minus.getBlocks(), minus.getTypes(), minus.getOperations()
local function find(list, name)
  for _, pair in ipairs(list) do if pair[1] == name then return pair[2] end end
  return nil
end
check("getVariables: {{variable, \"data\"}}",
      find(vs, "vx") == 7)
check("getTables: {{table, {\"data\"}}}",
      find(ts, "tx") ~= nil and find(ts, "tx")[1] == "d1")
check("getFunctions: {{function, \"code\"}}",
      (find(fs, "fx") or ""):find("code-fx", 1, true) ~= nil)
check("getTypes: {{type, \"code\"}}",
      (find(tys, "tyx") or ""):find("cv |f| = |1", 1, true) ~= nil)
check("getOperations: {{operation, \"code\"}}",
      (find(ops2, "ox") or ""):find("arg1", 1, true) ~= nil)
local blk = nil
for _, entry in ipairs(bs) do
  if entry[1] == "blk" then blk = entry[2] end -- {имя, содержимое}
end
local bvars, btabs, bfs, btys = 0, 0, 0, 0
if blk then
  for _, pair in ipairs(blk) do
    if pair[1] == "inner" and pair[2] == "v1" then bvars = bvars + 1 end
    if pair[1] == "itab" and pair[2][1] == "a" then btabs = btabs + 1 end
    if pair[1] == "ifn" and tostring(pair[2]):find("code-ifn", 1, true) then bfs = bfs + 1 end
    if pair[1] == "ity" and tostring(pair[2]):find("return |true|", 1, true) then btys = btys + 1 end
  end
end
check("getBlocks: {{имя, {{variable}, {table}, {function}, {type}}}}",
      bvars == 1 and btabs == 1 and bfs == 1 and btys == 1)

-- 42. get*(имя): одна сущность по имени; не string или не найдено — nil (ит. 43)
local oneV = minus.getVariables("vx")
check("getVariables(\"vx\") — пара {имя, значение}", oneV ~= nil and oneV[1] == "vx" and oneV[2] == 7)
check("getVariables: не string / не найдено — nil",
      minus.getVariables(42) == nil and minus.getVariables("нет") == nil)
local oneT = minus.getTables("tx")
check("getTables(\"tx\") — пара с элементами", oneT ~= nil and oneT[1] == "tx" and oneT[2][1] == "d1")
local oneF = minus.getFunctions("fx")
check("getFunctions(\"fx\") — код", oneF ~= nil and oneF[1] == "fx"
      and (oneF[2] or ""):find("code-fx", 1, true) ~= nil)
local oneTy = minus.getTypes("tyx")
check("getTypes(\"tyx\") — код", oneTy ~= nil and oneTy[1] == "tyx"
      and (oneTy[2] or ""):find("cv |f| = |1", 1, true) ~= nil)
local oneO = minus.getOperations("ox")
check("getOperations(\"ox\") — код", oneO ~= nil and oneO[1] == "ox"
      and (oneO[2] or ""):find("arg1", 1, true) ~= nil)
local oneB = minus.getBlocks("blk")
check("getBlocks(\"blk\") — {имя, содержимое}", oneB ~= nil and oneB[1] == "blk"
      and type(oneB[2]) == "table" and #oneB[2] == 4)
check("getBlocks: не string / не найдено — nil",
      minus.getBlocks({}) == nil and minus.getBlocks("zzz") == nil)

print(fails == 0 and "\nВСЕ ТЕСТЫ ПРОЙДЕНЫ" or ("\nПРОВАЛОВ: " .. fails))
os.exit(fails == 0 and 0 or 1)
