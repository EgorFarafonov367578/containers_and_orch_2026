#!/usr/bin/env bash
# Собрать кастомный образ бэкенда (Dockerfile из ЛР 1) и загрузить его
# в minikube без реестра — тот же приём, что в ЛР 3.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IMAGE="greetings-backend:lab4"

docker build -t "$IMAGE" "$SCRIPT_DIR/../lab1/backend"
minikube image load "$IMAGE"

echo "Образ $IMAGE загружен в minikube. Манифесты: $SCRIPT_DIR/manifests"
