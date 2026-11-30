# ЛР 4. More Kubernetes: своя связка из двух сервисов

Задача — развернуть в Kubernetes (minikube из ЛР 3) собственный сервис из
минимум двух контейнеров + init-контейнер, по аналогии с ЛР 2.

Взят не новый сервис, а связка из ЛР 1/2: бэкенд-«поздравлялка» (FastAPI,
кастомный образ по «хорошему» Dockerfile из ЛР 1) и llama.cpp с моделью
Qwen3-1.7B-GGUF. В ЛР 2 они жили в docker-compose (`lab1/run-stack.sh`), здесь
развернуты как два Deployment'а в одном кластере. Связка настоящая: бэкенд
ходит в модель через ClusterIP-сервис, без модели честно деградирует на
fallback (поведение из ЛР 1).

## Требования → чем закрыты

| Требование | Реализация |
|---|---|
| ≥ 2 Deployment | `greetings` (бэкенд) и `greetings-model` (llama.cpp) |
| Кастомный образ | `greetings`: собран из `lab1/backend/Dockerfile`, загружен `minikube image load`, `imagePullPolicy: IfNotPresent` |
| Deployment с init-контейнером | у `greetings`: init-контейнер `wait-for-model` (busybox ждёт `GET /health` модели) |
| Volume | у `greetings`: PVC `greetings-data` в `/data` + emptyDir `/tmp`; у модели: PVC `greetings-model-cache` под кэш GGUF |
| ConfigMap и/или Secret | ConfigMap `greetings-config` — весь env-контракт бэкенда (Secret не заводим, обоснование ниже) |
| Service | `greetings-model` — ClusterIP (внутренняя связка), `greetings` — NodePort 30080 (доступ снаружи) |
| Liveness/Readiness | у `greetings` обе на `/healthz`; у модели `startupProbe` + `livenessProbe` на `/health` |
| Лейблы | `app`, `component`, `tier`, `version`, `managed-by=lab4` на всех объектах |

## Архитектура

```
                    NodePort 30080
   curl/Swagger ──────────┬───────────────┐
                          ▼               │
              Service greetings (NodePort)│
                          │               │
              Pod greetings               │   /api/greeting → "source":"llm"
              ├─ init: wait-for-model ────┼── ждёт /health модели (ClusterIP)
              └─ app: greetings-backend   │
                 envFrom ConfigMap        │
                 volume: PVC /data ───────┘ history.jsonl
                          │
                          ▼ http://greetings-model:8080
              Service greetings-model (ClusterIP)
                          │
              Pod greetings-model (llama.cpp, Qwen3-1.7B-Q4_K_M)
                 volume: PVC /root/.cache/huggingface  ← GGUF 1.2 ГБ один раз
```

## Окружение

Ubuntu 24.04, Docker 27.x, minikube v1.39.0 (драйвер docker), kubectl v1.37.3,
Kubernetes v1.37.0. Кластер: `minikube start --driver=docker --cpus=6 --memory=12288`.

## Что где лежит

```
lab4/
  manifests/
    greetings_configmap.yml          # env-контракт бэкенда
    greetings_model_pvc.yml          # 5Gi под кэш GGUF
    greetings_model_service.yml      # ClusterIP 8080
    greetings_model_deployment.yml   # llama.cpp + startup/liveness + PVC
    greetings_pvc.yml                # 100Mi под /data
    greetings_deployment.yml         # init wait-for-model + пробы + PVC
    greetings_service.yml            # NodePort 30080
  build-and-load.sh                  # docker build + minikube image load
  screenshots/                       # Swagger UI, ответ API, dashboard
  README.md
```

## Ход работы

### 1. Кластер и образ

minikube/kubectl установлены в `~/.local/bin` (без sudo). Первый `minikube start`
качает kicbase (~508 МБ) и поднимает control-plane:

```
$ minikube start --driver=docker --cpus=6 --memory=12288
... Готово! kubectl настроен для использования кластера "minikube"
$ kubectl get nodes -o wide
minikube   Ready   control-plane   v1.37.0   192.168.49.2   containerd://2.3.4
```

Кастомный образ — из ЛР 1 без изменений, тег `lab4`:

```
$ bash build-and-load.sh
naming to docker.io/library/greetings-backend:lab4  done
$ minikube image ls | grep greetings
docker.io/library/greetings-backend:lab4
```

### 2. Деплой модели (Deployment #2, публичный образ)

```
$ kubectl create -f manifests/greetings_configmap.yml -f manifests/greetings_model_pvc.yml \
    -f manifests/greetings_model_service.yml -f manifests/greetings_model_deployment.yml
configmap/greetings-config created
persistentvolumeclaim/greetings-model-cache created
service/greetings-model created
deployment.apps/greetings-model created
```

Модель при первом старте качает GGUF с Hugging Face (1.2 ГБ), поэтому
`startupProbe` даёт до 10 минут (60 × 10 с), пока `liveness` вообще включится:

```
$ kubectl describe pod -l app=greetings-model | grep -E 'Startup|Liveness'
    Startup:      http-get http://:http/health delay=0s timeout=1s period=10s successThreshold=1 failureThreshold=60
    Liveness:     http-get http://:http/health delay=0s timeout=5s period=30s successThreshold=1 failureThreshold=5
Warning  Unhealthy  6m28s (x22 over 9m58s)  kubelet  Startup probe failed: ... statuscode: 503  # модель грузится
$ kubectl logs deploy/greetings-model | tail -2
srv  load_model: initializing, n_slots = 4 ...
srv  server_on_li: listening on http://0.0.0.0:8080
```

### 3. Деплой бэкенда (Deployment #1, свой образ + init)

```
$ kubectl create -f manifests/greetings_pvc.yml -f manifests/greetings_deployment.yml \
    -f manifests/greetings_service.yml
$ kubectl get pods
greetings-749f586755-chfzz         0/1   Init:0/1          # init ждёт модель
greetings-model-5f4f5cf9fd-8p2zj   1/1   Running
```

Init-контейнер — классический wait-for-dependency: крутит `wget
http://greetings-model:8080/health`, пока не ответит. Как только модель
поднялась, init выходит нулём и стартует приложение:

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

`source: "llm"` — значит запрос прошёл весь путь: NodePort → бэкенд →
ClusterIP-сервис → llama.cpp.

![Swagger UI бэкенда](screenshots/01-swagger-ui.png)

Ответ прямо из Swagger UI (`/docs`):

![Ответ /api/greeting в Swagger UI](screenshots/02-greeting-response.png)

### 5. Демо: модель легла → fallback, модель вернулась → llm

Деградация из ЛР 1 воспроизведена в кластере. `scale 0` + `rollout restart`
бэкенда — новый под честно встал в `Init:0/1` (init-контейнер не пускает
приложение без модели), старый под тем временем отдаёт fallback:

```
$ kubectl scale deploy/greetings-model --replicas=0
$ kubectl rollout restart deploy/greetings
$ kubectl get pods
greetings-78df8d7865-cv74g   0/1   Init:0/1     # ждёт модель
$ kubectl exec deploy/greetings -- python -c "import urllib.request,json; \
    print(json.load(urllib.request.urlopen('http://127.0.0.1:8000/api/greeting',timeout=30))['source'])"
fallback

$ kubectl scale deploy/greetings-model --replicas=1
$ kubectl rollout status deploy/greetings
deployment "greetings" successfully rolled out
$ curl -s http://192.168.49.2:30080/api/greeting | grep -o '"source":"llm"'
"source":"llm"
```

### 6. Демо: PVC — история и кэш переживают пересоздание подов

Журнал поздравлений на PVC, пода удаляли — файл цел:

```
$ kubectl exec deploy/greetings -- md5sum /data/history.jsonl
b155ebd1805270eb9d983a85d50294d5  /data/history.jsonl
$ kubectl delete pod greetings-78df8d7865-cv74g    # pod пересоздан
$ kubectl exec deploy/greetings -- md5sum /data/history.jsonl
b155ebd1805270eb9d983a85d50294d5  /data/history.jsonl
```

С кэшем модели была находка. Изначально PVC примонтирован к
`/root/.cache/llama.cpp` (как в volume из `run-stack.sh` ЛР 1) — но в текущем
образе `-hf` складывает GGUF в **HF-кэш** `/root/.cache/huggingface`, и PVC
оставался пустым (модель при рестарте качалась заново). Поправлено в манифесте;
после этого удаление пода модели готово за **10 секунд** вместо минутной
закачки — GGUF читается с PVC:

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

В Kubernetes Dashboard: 2 Deployment, 2 Pod, всё зелёное:

![minikube dashboard: workloads](screenshots/03-k8s-dashboard.png)

## Решения и обоснование

**ConfigMap без Secret.** ТЗ допускает «ConfigMap и/или Secret». В этой связке
нет данных, требующих секретов: бэкенд без auth, llama.cpp ключ не требует,
история — не персональные данные. Secret «для галочки» (выдуманный ключ,
который никто не проверяет) хуже его отсутствия, а добавление auth потребовало
бы правки кода ЛР 1 вне рамок ЛР 4. Вся конфигурация (`LLM_BASE_URL`,
`LLM_MODEL`, `RATE_LIMIT_RPM=30`, `LLM_REQUEST_TIMEOUT=120` под медленный
CPU-инференс, `APP_TZ`) вынесена в ConfigMap — Deployment переиспользуем между
окружениями без правок.

**Init-контейнер вместо «поднимется само».** Бэкенд переживает отсутствие
модели (fallback), но гонка стартов всё равно есть: без init первый запрос
после деплоя гарантированно получил бы fallback, хотя модель через 20 секунд
ожила бы. `wait-for-model` снимает вопрос: приложение вообще не стартует,
пока зависимость не готова — тот же паттерн, что job-waiter у БД.

**Пробы.** `/healthz` (liveness+readiness) — тот же путь, что HEALTHCHECK
образа из ЛР 1. У модели — `startupProbe`, потому что штатная загрузка
долгая (минуты): обычная liveness убила бы под на середине закачки GGUF, а
после готовности `liveness` перезапустит зависший llama-server.

**NodePort со стабильным портом 30080** вместо `kubectl expose` из ЛР 3 —
адрес не меняется между пересозданиями сервиса, его видно в манифесте.

## Развернуть с нуля

```bash
minikube start --driver=docker --cpus=6 --memory=12288
cd lab4 && bash build-and-load.sh
kubectl create -f manifests/greetings_configmap.yml -f manifests/greetings_model_pvc.yml \
  -f manifests/greetings_model_service.yml -f manifests/greetings_model_deployment.yml \
  -f manifests/greetings_pvc.yml -f manifests/greetings_deployment.yml \
  -f manifests/greetings_service.yml
curl http://$(minikube ip):30080/api/greeting   # дождаться готовности модели (~10 мин на первую закачку GGUF)
```

Порядок файлов не важен: бэкенд встанет в `Init:0/1` и подождёт модель сам.

## Проверка

| Проверка | Результат |
|---|---|
| 2 Deployment по числу сервисов | `greetings` 1/1, `greetings-model` 1/1 |
| Свой образ в Deployment | `greetings-backend:lab4`, IfNotPresent, собран из `lab1/backend/Dockerfile` |
| init-контейнер | `kubectl logs deploy/greetings -c wait-for-model` → `model is healthy` |
| Volume | history.jsonl и GGUF пережили удаление подов (md5 совпал, рестарт модели 10 с) |
| ConfigMap | `kubectl describe pod` → `Environment Variables from: greetings-config ConfigMap` |
| Service | ClusterIP у модели, NodePort 30080 у бэкенда, curl снаружи отвечает |
| Пробы | `Liveness/Readiness http-get /healthz` у бэкенда, `Startup/Liveness /health` у модели |
| Лейблы | `kubectl get all,cm,pvc -l managed-by=lab4` — вся связка |
| Связка | `source:"llm"`; scale модели 0 → `source:"fallback"`, scale 1 → снова `llm` |
