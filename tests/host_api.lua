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

-- 1. minusOperation: приоритет ниже co, работает из хоста
minus.minusOperation("hostMax", function(a, b)
  return (a.v or 0) >= (b.v or 0) and a or b
end)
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

-- 2. minusType: создание значения хост-типа
minus.minusType("hostPoint", function(args)
  return { x = args[1] or 0, y = args[2] or 0 }
end)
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

-- 3. Резервирование: cv с зарезервированным именем игнорируется
minus.commands["locked"] = true
r, o = run([[
_MINUS PROGRAM hostapi5
    cv |locked| = |1|;
    write |locked|;
_END_
]])
check("резерв команды (молча)", o == "locked")
minus.commands["locked"] = nil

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

-- 6. minus.hook: неизвестная команда уходит хосту
local hooked = nil
minus.hook = function(cmdText, node)
  if cmdText:find("^hostCmd") then hooked = cmdText; return true end
  return false
end
r, o = run([[
_MINUS PROGRAM hostapi7
    hostCmd |data|;
    write |done|;
_END_
]])
check("hook перехватил", hooked ~= nil and o == "done")

-- 7. minus.manual: каждая команда проходит через hook
minus.manual(true)
local seen = {}
minus.hook = function(cmdText) seen[#seen+1] = cmdText; return false end
r, o = run([[
_MINUS PROGRAM hostapi8
    write |x|;
_END_
]])
minus.manual(false)
minus.hook = nil
check("manual: команды видны хосту", o == "x" and #seen >= 1)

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
check("stopValue хосту", r.stopValue ~= nil and tostring(r.stopValue.v) == "code9")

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

print(fails == 0 and "\nВСЕ ТЕСТЫ ПРОЙДЕНЫ" or ("\nПРОВАЛОВ: " .. fails))
os.exit(fails == 0 and 0 or 1)
