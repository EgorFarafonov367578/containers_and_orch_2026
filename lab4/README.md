# ЛР 4. More Kubernetes: два Deployment, init-контейнер, PVC, пробы

Связка из ЛР 1/2 — бэкенд-«поздравлялка» (FastAPI) и llama.cpp с моделью
Qwen3-1.7B — развернута в minikube как два Deployment. В ЛР 2 она жила в
docker-compose (`lab1/run-stack.sh`), здесь это полноценные объекты Kubernetes:
свой образ бэкенда, init-контейнер, который ждёт модель, PVC для истории и кэша
весов, ConfigMap, два сервиса и три вида проб. Бэкенд ходит в модель через
ClusterIP-сервис, а без модели отдаёт fallback — поведение из ЛР 1 сохранено.

Рабочий стенд: `http://192.168.49.2:30080/api/greeting` отвечал
`"source":"llm"` — запрос проходил весь путь NodePort → бэкенд →
ClusterIP → llama.cpp.

## Требования и реализация

| Требование | Реализация |
|---|---|
| ≥ 2 Deployment | `greetings` (бэкенд) и `greetings-model` (llama.cpp) |
| Свой образ | `greetings-backend:lab4`: собран из `lab1/backend/Dockerfile`, загружен `minikube image load`, `imagePullPolicy: IfNotPresent` |
| init-контейнер | `wait-for-model` у бэкенда: busybox ждёт `GET /health` модели |
| Volume | бэкенд: PVC `greetings-data` в `/data` + emptyDir `/tmp`; модель: PVC `greetings-model-cache` под кэш GGUF |
| ConfigMap и/или Secret | ConfigMap `greetings-config` — весь env-контракт бэкенда; Secret обоснованно нет (ниже) |
| Service | модель: ClusterIP (внутренняя связка), бэкенд: NodePort 30080 (доступ снаружи) |
| Liveness/Readiness | бэкенд: обе на `/healthz`; модель: startup + readiness + liveness на `/health` |
| Лейблы сверх selector | `component`, `tier`, `version`, `managed-by=lab4` на всех объектах |

## Архитектура

```
                     NodePort 30080
     curl/Swagger ─────────┬──────────────┐
                           ▼              │
                Service greetings (NodePort)
                           │              │
                Pod greetings             │   /api/greeting → "source":"llm"
                ├─ init: wait-for-model ──┼── ждёт /health модели (ClusterIP)
                └─ app: greetings-backend │
                   envFrom ConfigMap      │
                   volume: PVC /data ─────┘ history.jsonl
                           │
                           ▼ http://greetings-model:8080
                Service greetings-model (ClusterIP)
                           │
                Pod greetings-model (llama.cpp, Qwen3-1.7B-Q4_K_M)
                   volume: PVC /root/.cache/huggingface  ← GGUF 1,2 ГБ один раз
```

## Окружение

Ubuntu 24.04, Docker 27.x, minikube v1.39.0 (драйвер docker), kubectl v1.37.3,
Kubernetes v1.37.0. Кластер: `minikube start --driver=docker --cpus=6
--memory=12288`. Minikube и kubectl — в `~/.local/bin` (без sudo), нужен в PATH.

## Файлы

```
lab4/
  manifests/
    greetings_configmap.yml          # env-контракт бэкенда
    greetings_model_pvc.yml          # 5Gi под кэш GGUF
    greetings_model_service.yml      # ClusterIP 8080
    greetings_model_deployment.yml   # llama.cpp (digest-пин) + Recreate + пробы
    greetings_pvc.yml                # 100Mi под /data
    greetings_deployment.yml         # init wait-for-model + пробы + PVC
    greetings_service.yml            # NodePort 30080
  build-and-load.sh                  # docker build + minikube image load
  screenshots/
  README.md
```

## Ход работы

### 1. Кластер и образ

Первый `minikube start` качает kicbase (~508 МБ) и поднимает control-plane:

```
$ minikube start --driver=docker --cpus=6 --memory=12288
... Готово! kubectl настроен для использования кластера "minikube"
$ kubectl get nodes -o wide
minikube   Ready   control-plane   v1.37.0   192.168.49.2   containerd://2.3.4
```

Образ бэкенда — из ЛР 1 без изменений, тег `lab4`:

```
$ bash build-and-load.sh
naming to docker.io/library/greetings-backend:lab4  done
$ minikube image ls | grep greetings
docker.io/library/greetings-backend:lab4
```

### 2. Деплой модели: публичный образ и три пробы

```
$ kubectl create -f manifests/greetings_configmap.yml -f manifests/greetings_model_pvc.yml \
    -f manifests/greetings_model_service.yml -f manifests/greetings_model_deployment.yml
configmap/greetings-config created
persistentvolumeclaim/greetings-model-cache created
service/greetings-model created
deployment.apps/greetings-model created
```

При первом старте модель качает GGUF с Hugging Face (1,2 ГБ), поэтому
`startupProbe` даёт до 10 минут (60 × 10 с), прежде чем включатся readiness и
liveness:

```
$ kubectl describe pod -l app=greetings-model | grep -E 'Startup|Readiness|Liveness'
    Liveness:     http-get http://:http/health delay=0s timeout=5s period=30s successThreshold=1 failureThreshold=5
    Readiness:    http-get http://:http/health delay=0s timeout=5s period=10s successThreshold=1 failureThreshold=3
    Startup:      http-get http://:http/health delay=0s timeout=1s period=10s successThreshold=1 failureThreshold=60
Warning  Unhealthy  6m28s (x22 over 9m58s)  kubelet  Startup probe failed: ... statuscode: 503  # модель грузится
$ kubectl logs deploy/greetings-model | tail -2
srv  load_model: initializing, n_slots = 4 ...
srv  server_on_li: listening on http://0.0.0.0:8080
```

### 3. Деплой бэкенда: свой образ и init-контейнер

```
$ kubectl create -f manifests/greetings_pvc.yml -f manifests/greetings_deployment.yml \
    -f manifests/greetings_service.yml
$ kubectl get pods
greetings-749f586755-chfzz         0/1   Init:0/1          # init ждёт модель
greetings-model-5f4f5cf9fd-8p2zj   1/1   Running
```

Init-контейнер крутит `wget http://greetings-model:8080/health`, пока модель не
ответит. Затем init выходит нулём и стартует приложение:

```
$ kubectl logs deploy/greetings -c wait-for-model
wget: can't connect to remote host (10.105.132.110): Connection refused
waiting for greetings-model...
...
model is healthy
```

### 4. Связка работает

```
$ minikube ip
192.168.49.2
$ time curl -s http://192.168.49.2:30080/api/greeting
{"date":"2026-11-30","holiday":null,"greeting":"С добрым осенним днем! ...",
 "source":"llm"}
real  0m2,328s
```

![Swagger UI бэкенда](screenshots/01-swagger-ui.png)

Тот же запрос прямо из Swagger UI (`/docs`):

![Ответ /api/greeting в Swagger UI](screenshots/02-greeting-response.png)

### 5. Модель легла → fallback, модель вернулась → llm

Так деградация из ЛР 1 выглядит в кластере. Гасим модель и перезапускаем
бэкенд: новый под честно встаёт в `Init:0/1` — init не пускает приложение без
модели, — а старый под тем временем отдаёт fallback:

```
$ kubectl scale deploy/greetings-model --replicas=0
$ kubectl rollout restart deploy/greetings
$ kubectl get pods
greetings-78df8d7865-cv74g   0/1   Init:0/1     # ждёт модель
$ kubectl exec deploy/greetings -- python -c "import urllib.request,json; \
    print(json.load(urllib.request.urlopen('http://127.0.0.1:8000/api/greeting',timeout=30))['source'])"
fallback
```

Возвращаем модель — бэкенд сам проходит init и снова даёт `llm`:

```
$ kubectl scale deploy/greetings-model --replicas=1
$ kubectl rollout status deploy/greetings
deployment "greetings" successfully rolled out
$ curl -s http://192.168.49.2:30080/api/greeting | grep -o '"source":"llm"'
"source":"llm"
```

Важно: это деградация зависимости, а не сбой readiness бэкенда. Readiness
бэкенда проверяет его собственный `/healthz` и не зависит от LLM, поэтому под
остаётся Ready и продолжает отдавать ответы.

### 6. PVC: история и кэш переживают пересоздание подов

Журнал поздравлений лежит на PVC. Удаляем под — файл цел:

```
$ kubectl exec deploy/greetings -- md5sum /data/history.jsonl
b155ebd1805270eb9d983a85d50294d5  /data/history.jsonl
$ kubectl delete pod greetings-78df8d7865-cv74g    # pod пересоздан
$ kubectl exec deploy/greetings -- md5sum /data/history.jsonl
b155ebd1805270eb9d983a85d50294d5  /data/history.jsonl
```

С кэшем модели была находка. Изначально PVC смонтирован в
`/root/.cache/llama.cpp` — по аналогии с volume из `run-stack.sh` ЛР 1. Но
текущий llama.cpp кэчирует GGUF в HF-кэш, `/root/.cache/huggingface`, и PVC
оставался пустым: после рестарта модель качалась заново. Поправили mountPath в
манифесте — и удаление пода модели теперь готово за 10 секунд вместо минутной
закачки, GGUF читается с PVC:

```
$ kubectl delete pod -l app=greetings-model && time kubectl wait --for=condition=Ready pod -l app=greetings-model
pod/greetings-model-77cf7ccf86-x2wpm condition met
ready in 10s
```

### 7. Лейблы и итоговое состояние

Вся связка находится одним селектором:

```
$ kubectl get all,cm,pvc -l managed-by=lab4
NAME                                   READY   STATUS    RESTARTS   AGE
pod/greetings-78df8d7865-z8mh8         1/1     Running   0          7m49s
pod/greetings-model-77cf7ccf86-x2wpm   1/1     Running   0          3m25s
service/greetings         NodePort    8000:30080/TCP
service/greetings-model   ClusterIP   8080/TCP
deployment.apps/greetings               1/1
deployment.apps/greetings-model         1/1
configmap/greetings-config   DATA 6
persistentvolumeclaim/greetings-data            Bound  100Mi
persistentvolumeclaim/greetings-model-cache     Bound  5Gi
```

В Kubernetes Dashboard: два Deployment, два пода, всё зелёное:

![minikube dashboard: workloads](screenshots/03-k8s-dashboard.png)

## Решения

**ConfigMap без Secret.** ТЗ допускает «ConfigMap и/или Secret». Шифровать
нечего: бэкенд без auth, llama.cpp ключ не требует, журнал поздравлений — не
персональные данные. Secret «для галочки» хуже его отсутствия. Вся
конфигурация вынесена в ConfigMap — `LLM_BASE_URL`, `LLM_MODEL`,
`RATE_LIMIT_RPM=30` (в коде дефолт 5/мин, для демо с моделью смягчаем),
`LLM_REQUEST_TIMEOUT=120` (CPU-инференс генерирует ~200 токенов десятки
секунд), `APP_TZ`. Настройка отделена от Deployment: поведение связки меняется
только правкой ConfigMap.

**Init-контейнер вместо «поднимется само».** Бэкенд переживает отсутствие
модели, но гонка стартов остаётся: без init первый запрос после деплоя мог бы
получить fallback — модель поднимается десятки секунд, и успеть спросить её в
это окно реально, хотя и не гарантированно. `wait-for-model` снимает вопрос:
приложение не стартует, пока зависимость не готова. Тот же паттерн, что
job-waiter у БД.

**Три пробы у модели.** Загрузка GGUF длится минутами, поэтому `startupProbe`
(до 10 минут) прикрывает старт: обычная liveness убила бы контейнер посреди
закачки. `readiness` (10 с) режет endpoints сервиса — запрос не приходит в под,
пока `/health` не отвечает. `liveness` (30 с, мягче) перезапускает контейнер, а
не под: под остаётся на месте, перезапускается только llama-server.

**Digest вместо тега.** Образ модели запинен по digest
`sha256:01f07900…76e2ef` — мутабельный тег `server` это тот же риск, что
`python:latest` в ЛР 1: сегодня он работает, завтра тег переставят на другую
сборку. Digest проверен живым прогоном: совпадает в docker на хосте и в
containerd кластера.

**Recreate для модели.** Однорепличная inference-развертка с RWO-PVC:
RollingUpdate держал бы две копии llama.cpp одновременно (2+ GiB лишней
памяти), а zero-downtime здесь не нужен — бэкенд переносит недоступность модели
fallback'ом. Recreate гасит старый под до запуска нового.

**NodePort со стабильным портом 30080.** В отличие от `kubectl expose` из
ЛР 3, адрес не меняется между пересозданиями сервиса и виден в манифесте.

## Развернуть с нуля

```bash
minikube start --driver=docker --cpus=6 --memory=12288
cd lab4 && bash build-and-load.sh
kubectl create -f manifests/greetings_configmap.yml -f manifests/greetings_model_pvc.yml \
  -f manifests/greetings_model_service.yml -f manifests/greetings_model_deployment.yml \
  -f manifests/greetings_pvc.yml -f manifests/greetings_deployment.yml \
  -f manifests/greetings_service.yml
curl http://$(minikube ip):30080/api/greeting   # первая закачка GGUF ~10 мин
```

Порядок файлов не важен: бэкенд встанет в `Init:0/1` и подождёт модель сам.
Повторное применение — `kubectl apply -f manifests/`: PVC и данные (история, кэш
GGUF) не трогаются, рестартует только изменённое.

## Проверка

| Проверка | Результат |
|---|---|
| 2 Deployment по числу сервисов | `greetings` 1/1, `greetings-model` 1/1 |
| Свой образ в Deployment | `greetings-backend:lab4`, IfNotPresent, собран из `lab1/backend/Dockerfile` |
| init-контейнер | `kubectl logs deploy/greetings -c wait-for-model` → `model is healthy`; exit code 0 |
| Volume | history.jsonl и GGUF пережили удаление подов (md5 совпал, рестарт модели 10 с) |
| ConfigMap | `kubectl describe pod` → `Environment Variables from: greetings-config ConfigMap` |
| Service | ClusterIP у модели, NodePort 30080 у бэкенда, curl снаружи отвечает |
| Пробы | `Liveness/Readiness /healthz` у бэкенда; `Startup/Readiness/Liveness /health` у модели |
| Лейблы | `kubectl get all,cm,pvc -l managed-by=lab4` — вся связка |
| Связка | `source:"llm"`; scale модели 0 → `source:"fallback"`, scale 1 → снова `llm` |

## Текущее состояние и ограничения

Стенд остановлен `minikube stop` (не удалением): объекты, образ и данные на PVC
сохранены, восстановление — `minikube start`.

- Rate limit бэкенда 30 запросов/мин на IP (конфиг из ЛР 1): частые прогоны
  через Swagger упираются в 429.
- Развёртывание на чистом кластере требует доступа к huggingface.co: первая
  закачка GGUF ~1,2 ГБ.
