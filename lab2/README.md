# ЛР 2. Docker Compose

Собрали поздравлялку из ЛР 1 в compose-проект из 4 сервисов:

- `model-init` - init-контейнер, один раз скачивает модель Qwen3-1.7B (GGUF) в volume и завершается;
- `llm-server` - llama.cpp, отдает модель по OpenAI-совместимому API;
- `backend` - бэкенд из ЛР 1, собирается из его Dockerfile;
- `frontend` - nginx: страница с кнопкой + проксирование `/api/` на бэкенд.

```
lab2/
  docker-compose.yml
  .env
  model-init/          # Dockerfile и скрипт скачивания модели
  frontend/            # index.html и шаблон конфига nginx
  screenshots/
```

## Запуск

```bash
cd lab2
docker compose up -d --build
```

Первый раз качается модель (~1.3 ГБ, у нас ~25 сек), дальше init видит
файл и сразу выходит. После старта открыть http://localhost:8080 или
`curl localhost:8080/api/greeting`.

Остановить - `docker compose down`, вместе с volume - `docker compose down -v`.

![frontend](screenshots/frontend.png)

## Что в compose-файле

| Требование | Как сделано |
|---|---|
| init + 2 app сервиса | `model-init` + `llm-server`, `backend`, `frontend` |
| сборка из Dockerfile + имя образа | `model-init` → `greetings-model-init:lab2`, `backend` → `greetings-backend:lab2` (из `../lab1/backend`) |
| имена контейнеров | `container_name: greetings-*` |
| depends_on | init → llm-server → backend → frontend, с `condition` |
| volume | `models` (модель), `backend-data` (история), статика фронта |
| порт наружу | только `frontend`, `8080:80` |
| command / entrypoint | `command` у `llm-server` и `backend`, `ENTRYPOINT` у init в Dockerfile |
| healthcheck | `llm-server`, `backend`, `frontend` |
| env в `.env` | в compose значений нет, только `env_file: .env` и `${...}` |
| одна сеть | `greetings-net` (в докере `greetings-compose-net`), подсеть из `.env` |

Порядок старта сделали через условия: `llm-server` ждет
`service_completed_successfully` от init, бэкенд и фронт ждут
`service_healthy`. Без healthcheck'ов depends_on ждет только запуска
контейнера, и бэкенд стартовал бы раньше, чем загрузится модель.

Что пришлось поменять по ходу:

- За nginx бэкенд видел у всех запросов IP nginx, и rate limit (5 в минуту)
  получался общим на всех. Поэтому у бэкенда в `command` добавлены
  `--proxy-headers --forwarded-allow-ips <наша подсеть>`, а nginx
  перезаписывает `X-Forwarded-For`, так что подставить чужой IP нельзя.
- nginx падал, если бэкенд еще не поднят (`host not found in upstream`).
  Добавили `resolver 127.0.0.11`, теперь имя резолвится на каждый запрос.
- `.env` был в `.gitignore` из шаблона для Python, добавили исключение
  `!lab2/.env` (секретов там нет).

## Проверка

```
$ docker compose ps -a
NAME                   SERVICE      STATUS                      PORTS
greetings-backend      backend      Up 16 seconds (healthy)     8000/tcp
greetings-frontend     frontend     Up 10 seconds (healthy)     0.0.0.0:8080->80/tcp
greetings-llm-server   llm-server   Up 21 seconds (healthy)
greetings-model-init   model-init   Exited (0) 22 seconds ago

$ curl -s localhost:8080/api/greeting
{"date":"2026-11-30","holiday":null,"greeting":"Тёплого осеннего дня! Пусть каждый день будет таким же добрым и наполненным радостью, как эта погода.","source":"llm"}
```

Rate limit: 6-й запрос за минуту получает 429, а запрос из другого
контейнера проходит, т.е. лимит считается по клиенту:

```
$ for i in 1 2 3 4 5 6; do curl -s -o /dev/null -w "%{http_code} " localhost:8080/api/greeting; done
200 200 200 200 200 429
$ docker run --rm --network greetings-compose-net curlimages/curl:8.23.0 -s -o /dev/null -w "%{http_code}\n" http://frontend/api/greeting
200
```

Если остановить модель, бэкенд отдает шаблонное поздравление:

```
$ docker compose stop llm-server
$ curl -s localhost:8080/api/greeting
{"date":"2026-11-30","holiday":null,"greeting":"Тёплого осеннего дня!","source":"fallback"}
```

## Ответы на вопросы

**1. Можно ли ограничивать ресурсы для сервисов в docker-compose.yml?**

Да, через `deploy.resources` (в Compose v2 работает и без Swarm), либо
старыми ключами `mem_limit`, `cpus`. Это те же cgroups, что у
`docker run --memory --cpus`. У нас лимиты стоят на llm-server, backend и frontend, например
у модели:

```yaml
deploy:
  resources:
    limits:
      cpus: "4"
      memory: 3G
```

Проверили через `docker stats`:

```
NAME                   CPU %     MEM USAGE / LIMIT
greetings-frontend     0.00%     14.84MiB / 128MiB
greetings-backend      0.13%     39.43MiB / 512MiB
greetings-llm-server   3.30%     1.149GiB / 3GiB
```

**2. Как запустить только определенный сервис?**

`docker compose up -d <сервис>`, но тогда поднимутся и все его зависимости
из depends_on. Например `docker compose up -d backend` запустит еще init и
llm-server. Чтобы запустить строго один сервис, нужен флаг `--no-deps`:

```
$ docker compose up -d --no-deps frontend
$ curl -s -o /dev/null -w "%{http_code}\n" localhost:8080/api/greeting
502
```

(фронт работает, но бэкенда нет, поэтому 502)

Еще можно `docker compose run --rm <сервис>` для разовых задач, например
перезапустить init, или вынести сервис в `profiles`, тогда он запускается
только с `--profile`.
