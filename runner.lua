-- Раннер Minus 5.0: программа-хост, исполняющая MNS-файлы.
-- Ядро minus.lua работает только с кодом: файлы здесь читает хост и
-- загружает их в ядро через minus.set; окружение — через minus.setWriter,
-- minus.setReader и колбэк minus.onHost (библиотеки для add).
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

minus.setWriter(function(str) io.write(str) end)
minus.setReader(function() return io.read("l") end)

-- add |имя|: программа сама читает файл библиотеки и загружает код в ядро
minus.onHost = function(cmd, args)
  if cmd[2] == "add" and args and args[1] then
    local name = args[1]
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
      return true, code -- контракт колбэка: статус + код в result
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
