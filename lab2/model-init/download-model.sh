#!/bin/sh
# качает модель в volume, если ее там еще нет
set -eu

: "${MODEL_URL:?MODEL_URL не задан}"
: "${MODEL_FILE:?MODEL_FILE не задан}"
MODEL_DIR="${MODEL_DIR:-/models}"

target="$MODEL_DIR/$MODEL_FILE"
part="$target.part"

if [ -s "$target" ]; then
    echo "модель уже скачана: $target ($(du -h "$target" | cut -f1))"
    exit 0
fi

echo "качаю $MODEL_URL -> $target"
# -C - докачка, если прошлый запуск оборвался
curl -fL --retry 5 --retry-delay 3 --retry-all-errors -C - -o "$part" "$MODEL_URL"

if [ -n "${MODEL_SHA256:-}" ]; then
    echo "проверяю sha256..."
    if ! echo "$MODEL_SHA256  $part" | sha256sum -c -s; then
        echo "sha256 не совпал, удаляю $part" >&2
        rm -f "$part"
        exit 1
    fi
fi

mv "$part" "$target"
echo "готово: $target ($(du -h "$target" | cut -f1))"
