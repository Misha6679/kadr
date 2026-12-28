#!/bin/bash
# Первый вызов metal на машинах GitHub иногда зависает навсегда. Прерываем его и пробуем снова.
# Команды timeout в macOS нет, поэтому время ограничивает perl.
limit() { perl -e 'alarm shift; exec @ARGV' "$@"; }

for attempt in 1 2 3; do
  limit 120 xcrun -sdk iphoneos metal --version && exit 0
  echo "metal не ответил, попытка $attempt"
done
limit 600 xcodebuild -downloadComponent MetalToolchain
