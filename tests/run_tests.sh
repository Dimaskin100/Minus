#!/usr/bin/env bash
# Тесты интерпретатора Minus 5.0: примеры + API хоста.
cd "$(dirname "$0")/.." || exit 1
pass=0; fail=0
for exp in tests/expected/*.txt; do
  name=$(basename "$exp" .txt)
  if [ "$name" = "14_get" ]; then
    actual=$(echo "hello stdin" | lua minus.lua "examples/$name.minus" 2>&1)
  else
    actual=$(timeout 20 lua minus.lua "examples/$name.minus" 2>&1)
  fi
  expected=$(cat "$exp")
  if [ "$actual" = "$expected" ]; then
    echo "ok   $name"; pass=$((pass+1))
  else
    echo "FAIL $name"; echo "  ожидалось: [$expected]"; echo "  получено:  [$actual]"; fail=$((fail+1))
  fi
done
lua tests/host_api.lua minus.lua || fail=$((fail+1))
echo "-----"
echo "примеры: $pass ok, $fail fail"
[ "$fail" -eq 0 ]
