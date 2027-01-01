-- Раннер Minus 5.0: программа-хост, исполняющая MNS-файлы.
-- Ядро minus.lua работает только с кодом: файлы здесь читает хост и
-- загружает их в ядро через minus.set. Хуки объявляет хост — ядро только
-- вызывает их (вердикт владельца, ит. 40): write/get/add — команды хосту.
--
--   lua runner.lua program.mns     # запуск из файла
--   lua runner.lua -               # программа из stdin
local dir = (arg and arg[0] or ""):match("^(.-)[^/\\]+$")
local minus = dofile(dir .. "minus.lua")

local path = arg and arg[1] or ""
local src
if path == "-" then
  src = io.read("a")
  if not src or src == "" then
    io.stderr:write("minus: пустой stdin\n")
    os.exit(1)
  end
else
  local f = io.open(path, "r")
  if not f then
    io.stderr:write("minus: файл не найден: " .. path .. "\n")
    os.exit(1)
  end
  src = f:read("a")
  f:close()
end
local baseDir = (path ~= "-" and path:match("(.-)[^/\\]+$")) or ""
minus.baseDir = baseDir

-- хук хоста: write — печать, get — строка ввода, add — код библиотеки
minus.onHost = function(cmd, args)
  local c = cmd and cmd[2]
  if c == "write" then
    for _, s in ipairs(args or {}) do io.write(s) end
    return true
  end
  if c == "get" then
    return true, io.read("l")
  end
  if c == "add" then
    local name = args and args[1]
    if not name then return false end
    local function rf(p)
      local f = io.open(p, "r")
      if not f then return nil end
      local s = f:read("a")
      f:close()
      return s
    end
    local code = rf(baseDir .. name .. ".mns") or rf(name .. ".mns")
        or rf(baseDir .. name .. ".minus") or rf(name .. ".minus")
        or rf(baseDir .. name .. ".mlib") or rf(name .. ".mlib")
    if code then
      minus.set(code) -- код библиотеки загружается в ядро хостом
      return true, code -- контракт хука: статус + код в result
    end
  end
  return false
end

minus.set(src)
minus.start(src)
if minus.lastError then
  io.stderr:write("minus: ошибка: " .. minus.lastError .. "\n")
  os.exit(1)
end
