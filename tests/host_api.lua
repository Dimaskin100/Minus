-- Тест API хоста: резервирование, minusType/minusOperation, hook,
-- manual, ignoreMarker, infinityLimit, minus.link, minus.set/start.
local minus = dofile(arg[1] or "minus.lua")

local fails = 0
local function check(name, cond)
  if cond then print("ok   " .. name)
  else print("FAIL " .. name); fails = fails + 1 end
end

local out = {}
minus.setWriter(function(s) out[#out+1] = s end)
local function output() return table.concat(out) end
local function run(src)
  out = {}
  local r = minus.start(src)
  return r, output()
end

-- 1. minusOperation(one, op, two): приоритет ниже co, работает из хоста
minus.minusOperation = function(one, op, two)
  if op == "hostMax" then
    return ((one.v or 0) >= (two.v or 0)) and one or two
  end
  return nil
end
local r, o = run([[
_MINUS PROGRAM hostapi1
    cv |m| = |3| _hostMax_ |9|;
    write |m|;
_END_
]])
check("minusOperation", o == "9")

-- co перекрывает minusOperation
r, o = run([[
_MINUS PROGRAM hostapi2
    co |hostMax|;
        return |arg1|;
    end;
    cv |m| = |3| _hostMax_ |9|;
    write |m|;
_END_
]])
check("co выше minusOperation", o == "3")
minus.minusOperation = nil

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
minus.onHost = function(cmd, args, body)
  if cmd[2] == "hostCmd" then hooked = cmd[2]; return true end
  return false
end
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
minus.onHost = function(cmd) seen[#seen+1] = cmd[2]; return false end
r, o = run([[
_MINUS PROGRAM hostapi8
    write |x|;
_END_
]])
minus.manual(false)
minus.onHost = nil
check("manual: команды видны хосту", o == "x" and #seen >= 1)

-- 7b. result записывается по ссылке возврата
minus.onHost = function(cmd)
  if cmd[2] == "hostGet" then return true, "hostval" end
  return false
end
r, o = run([[
_MINUS PROGRAM hostapi7b
    hostGet>v|r|;
    write v|r|;
_END_
]])
check("host result по ссылке", o == "hostval")
minus.onHost = nil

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
minus.onHost = function(cmd, args, body)
  if cmd[2] == "hostBlock" then
    return true, "hostblock-ok"
  end
  return false
end
r, o = run([[
_MINUS PROGRAM hostapi7d
    hostBlock>v|r|;
        write |НЕ ДОЛЖНО ПЕЧАТАТЬСЯ|;
    end;
    write v|r|;
_END_
]])
check("endCommands: тело хосту", o == "hostblock-ok")
minus.onHost = nil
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

-- 12. minus.setReader: ввод инжектируется хостом
minus.setReader(function() return "injected-line" end)
r, o = run([[
_MINUS PROGRAM hostapi12
    get>v|line|;
    write |line|;
_END_
]])
check("setReader", o == "injected-line")
minus.setReader(nil)

-- 13. minus.setLibraryLoader: библиотеки грузятся из памяти хоста
minus.setLibraryLoader(function(name)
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
minus.setLibraryLoader(nil)

-- 14. minus.safeArgument: токен белого списка приходит как minus|токен|
minus.safeArgument({ "=" })
local gotArgs
minus.onHost = function(cmd, args)
  if cmd[2] == "hostEq" then gotArgs = args; return true end
  return false
end
r, o = run([[
_MINUS PROGRAM hostapi14
    hostEq |a|, =;
_END_
]])
check("safeArgument (токен защищён)", gotArgs and gotArgs[2] == "minus|=|")
check("safeArgument (расшифровка link)",
  gotArgs and tostring(minus.link(gotArgs[2])) == "=")
minus.onHost = nil
minus.safeArgument(nil)

-- 15. cty возвращает произвольное значение (а return |true|; — маркер полей)
r, o = run([[
_MINUS PROGRAM hostapi15
    cty |double|;
        return |arg| _+_ |arg|;
    end;
    cv |s| = double |ab|;
    write v|s|;
_END_
]])
check("cty возвращает значение", o == "abab")

-- 16. Глобальные колбэки хоста: function minusOperation / minusType
_G.minusOperation = function(one, op, two)
  if op == "gmax" then return ((one.v or 0) >= (two.v or 0)) and one.v or two.v end
  return nil
end
r, o = run([[
_MINUS PROGRAM hostapi16
    cv |m| = |3| _gmax_ |9|;
    write v|m|;
_END_
]])
check("глобальная minusOperation", o == "9")
_G.minusOperation = nil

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

-- 18. add: библиотека запрашивается у главного колбэка minus
_G.minus = function(cmd, args)
  if cmd[2] == "add" and args[1] == "hostlib" then
    return true, [[_MINUS LIBRARY hostlib
    cf |hfn|;
        write |from-host|;
    end;
_END_]]
  end
  return false
end
r, o = run([[
_MINUS PROGRAM hostapi18
    add |hostlib|, |false|;
    hfn |void|;
_END_
]])
check("add через колбэк хоста", o == "from-host")
_G.minus = nil

-- 19. Приёмник >tab|...|: результат хоста дописывается в таблицу
minus.onHost = function(cmd)
  if cmd[2] == "hostRow" then return true, "row1" end
  return false
end
r, o = run([[
_MINUS PROGRAM hostapi19
    hostRow>tab|rows|;
    write tab|rows|^|1|;
_END_
]])
check("приёмник >tab|", o == "row1")
minus.onHost = nil

-- 21. Транспорт: заголовок table: + дыры u|| (roundtrip идемпотентен по дырам)
r, o = run([[
_MINUS PROGRAM hostapi21
    ct |nums| = |1|, |2|, |3|;
    table.del |nums| |2|;
    tableToText>v|packed| tl|nums|;
    write v|packed|;
    write | |;
    textToTable>tab|back| v|packed|;
    write tab|back|^|1|;
    write | |;
    write tab|back|^|2|;
    write | |;
    write tab|back|^|3|;
_END_
]])
check("транспорт: заголовок + дыры",
  o == "table number|1|, void, number|3| 1   3")

-- 22. Дыра и void различаются в транспорте (del vs free)
r, o = run([[
_MINUS PROGRAM hostapi22
    ct |xs| = |a|, |c|;
    table.free |xs| |1|;
    tableToText>v|s| tl|xs|;
    write v|s|;
_END_
]])
check("транспорт: void ячейка = void", o == "table void, symbol|c|")

-- 23. Контекстные переменные: name/v|name|, fn/v|fn| (канон Т-5, l.name удалена)
r, o = run([[
_MINUS PROGRAM hostapi23
    write name;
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

-- 24. tb| — новый вариант tab| (Т-4): полный синоним
r, o = run([[
_MINUS PROGRAM hostapi24
    ct |nums| = |1|, |2|;
    table.add>tb|nums| |3|;
    write tb|nums|^|3|;
    write |;|;
    write tb|nums|;
    write |;|;
    table.get>v|snap| |nums|;
    write v|snap|;
_END_
]])
check("tb| синоним tab|", o == "3;3;table number|1|, number|2|, number|3|")
minus.onHost = function(cmd) if cmd[2] == "hostRow" then return true, "r1" end return false end
r, o = run([[
_MINUS PROGRAM hostapi24b
    hostRow>tb|rows|;
    write tb|rows|^|1|;
_END_
]])
check("tb| приёмник хоста", o == "r1")
minus.onHost = nil

-- 25. P0: table.delete — удаление со сдвигом (плотно), table.del — с дырой
r, o = run([[
_MINUS PROGRAM hostapi25
    ct |xs| = |a|, |b|, |c|, |d|;
    table.delete |xs| |2|;
    write tab|xs|;
    write |;|;
    write tab|xs|^|2|;
    write |;|;
    ct |ys| = |a|, |b|, |c|, |d|;
    table.del |ys| |2|;
    write tab|ys|;
    write |;|;
    write tab|ys|^|2|;
    write |;|;
    write tab|ys|^|4|;
    write |;|;
    table.compress |ys|;
    write tab|ys|;
    write |;|;
    write tab|ys|^|2|;
_END_
]])
check("table.delete со сдвигом / table.del с дырой", o == "3;c;4; ;d;3;c")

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

-- 27. P0: table.get — таблица текстом, приёмник только v|
r, o = run([[
_MINUS PROGRAM hostapi27
    ct |xs| = |1|, |2|;
    table.get>v|snap| |xs|;
    write v|snap|;
    write |;|;
    textToTable>tb|back| v|snap|;
    write tb|back|^|2|;
_END_
]])
check("table.get текстом + roundtrip", o == "table number|1|, number|2|;2")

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
    table.add>tab|outer| tl|inner|;
    write tab|outer|;
    write |;|;
    write tab|outer|^|2|;
_END_
]])
check("вложенность запрещена (void)", o == "2; ")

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

print(fails == 0 and "\nВСЕ ТЕСТЫ ПРОЙДЕНЫ" or ("\nПРОВАЛОВ: " .. fails))
os.exit(fails == 0 and 0 or 1)
