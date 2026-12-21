# ДЗ 4. Управление трафиком, доставка и наблюдаемость

Для платёжной системы из [ДЗ 1](1-requirements.md) настроены два окружения на [платформе ДЗ 3](3-platform.md).
Условия повторов, бюджеты и цели взяты из [ДЗ 2](2-architecture.md). Для контроля SLO выбран S3, проверка статуса платежа. Это самый частый запрос API, до 1500 запросов/с из 2118 на пике.

## 1. Трафик через Istio

В dev и prod [Gateway и VirtualService](../deploy/payment-service/templates/ingress.yaml) называются `payment-service`.
Селектор `istio: ingressgateway` совпадает с меткой подов `istio-ingressgateway` в `istio-ingress`.
Предполагается стандартная видимость Gateway между пространствами имён Istio.
Шлюз завершает HTTPS на 443 с сертификатом `payments-tls` для домена из values окружения.
После проверки метода и пути он направляет запрос на `payment-service.payments.svc.cluster.local:80`, далее в контейнер на 8080.
Сопоставления повторяют [OpenAPI](../api/gateway.openapi.yaml). Сервис и обработчик обмениваются заданиями через outbox в Cloud SQL. Прямых HTTP-вызовов между ними нет.

[DestinationRule](../deploy/payment-service/templates/destination-rule.yaml) задаёт `ISTIO_MUTUAL` для подключения к API.
У [сервиса](../deploy/payment-service/templates/peer-authentication.yaml) и [обработчика](../deploy/payment-worker/templates/peer-authentication.yaml) своя PeerAuthentication по метке `app`.
Входящий трафик каждого приложения требует `STRICT`. Единственное исключение `DISABLE` относится к порту контейнера 9090 для метрик.
Порт 8080 остаётся под mTLS. Внешние соединения с базой и провайдером используют собственный TLS.

### MAPPING

Значения [BUDGET](2-architecture.md#5-задержка-budget) приведены в миллисекундах. Порядок чисел в третьем столбце — бюджет связи, таймаут попытки, общее число попыток и пауза. Маршруты заданы в [общих values](../deploy/payment-service/values.yaml).

| Связь | Операция и идемпотентность | Бюджет / таймаут / n / пауза | VirtualService и маршрут | timeout | retries |
| --- | --- | --- | --- | --- | --- |
| 3a | createPayment, да по ключу продавца и хешу тела | 1000 / 1000 / 1 / 0 | payment-service / create-payment | 1000ms | `attempts: 0` |
| 3b | applyProviderEvent, да по event_id | 800 / 800 / 1 / 0 | payment-service / apply-provider-event | 800ms | `attempts: 0` |
| 3c | getOperation, да, чтение | 350 / 350 / 1 / 0 | payment-service / get-operation | 350ms | `attempts: 0` |
| 3d | createRefund, да по ключу продавца | 1250 / 1250 / 1 / 0 | payment-service / create-refund | 1250ms | `attempts: 0` |
| 3e | createPayout, да по ключу продавца | 1750 / 1750 / 1 / 0 | payment-service / create-payout | 1750ms | `attempts: 0` |

В каждой строке число повторов равно n − 1 = 0. Поэтому `perTryTimeout`, `retryOn` и `backoff` не нужны.
Даже при 503, 504 или разрыве соединения дедлайн текущего запроса не позволяет вторую попытку.
Например, для S3 из 500 мс выделено 150 мс сети и шлюзу, остаётся 350 мс на API вместе с SQL.
После 429 новый запрос возможен по Retry-After за рамками исходного вызова.

За пределами mesh действуют контракты клиентов из ДЗ 2. В репозитории нет исходного кода этих клиентов.

- Для 1a, 1b, 1c, 1d и 2 вызывающая сторона задаёт одну попытку с дедлайном 1200, 500, 1500, 2000 и 1000 мс соответственно.
- Для 4a–4e SQL-клиент API ограничивает транзакции с ожиданием соединения соответственно 800, 600, 200, 1000 и 1450 мс. Для 5a, 5b, 5c SQL-клиент обработчика выделяет 100, 200 и 500 мс. Везде одна попытка.
- Для 6 и 7 HTTPS-клиент обработчика допускает две попытки по 2000 мс с паузой 200 мс, всего 4200 мс. Повтор с прежним ключом возможен при 503, 504 или разрыве связи. При 429 обработчик соблюдает Retry-After и переносит задание, если срок выходит за бюджет. Ошибки 400, 401, 403, 404 и 409 не повторяет. Следующую доставку планирует outbox. Istio не добавляет повторов к этим HTTPS-вызовам.

### POOL

Политика относится к `payment-service`. Лимиты действуют на каждом клиентском прокси отдельно.

| Поле DestinationRule | Значение | Влияние на запросы при нагрузке или отказе |
| --- | --- | --- |
| `trafficPolicy.loadBalancer.simple` | `LEAST_REQUEST` | При равных весах Envoy выбирает из двух случайных подов тот, у которого меньше активных запросов. Занятый медленными транзакциями под получает меньше работы. |
| `trafficPolicy.connectionPool.tcp.maxConnections` | 1024 | При достижении предела новых TCP-соединений к API не открывается. Запрос может дождаться свободного соединения в очереди. |
| `trafficPolicy.connectionPool.http.http1MaxPendingRequests` | 128 | При переполнении очереди ожидания прокси отклоняет новые запросы с 503. Лимит одновременных запросов `http2MaxRequests` равен 1024. |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | 5 | Пять последовательных 5xx от одного экземпляра дают основание исключить его. Базовый срок 30 с, интервал проверки 5 с, предел исключения 33% пула. В dev с одной репликой резервного экземпляра нет. |

## 2. Доставка через Argo CD

В [dev](../deploy/argocd/dev.yaml) и [prod](../deploy/argocd/prod.yaml) по три пары Application и AppProject.
Для каждой пары разрешены только репозиторий проекта, один кластер, одно пространство имён и нужные типы объектов.
Создание кластерных ресурсов запрещено. Пространства имён и CRD подготовлены платформой.

- `payments-<env>` рендерит из двух источников общие чарты `deploy/payment-service` и `deploy/payment-worker` с `values-<env>.yaml` в `payments`. Только в prod нужны HPA и PDB.
- `payments-monitoring-<env>` рекурсивно читает `monitoring/` и доставляет в `monitoring` только PodMonitor и PrometheusRule. Обычные файлы для promtool создаются во временном каталоге, тесты находятся в `scripts/tests/`.
- `payments-telemetry-<env>` доставляет только [Telemetry](../deploy/telemetry/gateway.yaml) из `deploy/telemetry/` в `istio-ingress`. Доступа к Deployment шлюза у проекта нет.

Все источники следят за `main` после слияния работы. В dev автоматическая синхронизация с `prune` и `selfHeal` удаляет устаревшие ресурсы и исправляет ручные изменения, чтобы тесты проверяли состояние из Git.
В prod оператор выбирает проверенный в dev коммит для всех источников, смотрит diff и запускает синхронизацию вручную. Удаление подтверждает отдельным выбором prune. Автоматическое исправление отключено, чтобы сохранить экстренные правки до разбора и переноса в Git.

В prod шаблон Deployment API опускает `spec.replicas`. Для этого Deployment Argo CD игнорирует `/spec/replicas` при сравнении и соблюдает исключение при применении благодаря `RespectIgnoreDifferences=true`. HPA управляет диапазоном 12–15. У обработчика и в dev число реплик остаётся под управлением Git.

## 3. Сбор метрик

### SCRAPE

| Источник | Ресурс сбора | Селектор подов | Порт | Путь | interval |
| --- | --- | --- | --- | --- | --- |
| Входной шлюз Istio | PodMonitor `payments-gateway` | `istio=ingressgateway` в `istio-ingress` | http-envoy-prom (15090) | /stats/prometheus | 15s |
| payment-service, приложение | PodMonitor `payments` | `app in (payment-service,payment-worker)` в `payments` | http-metrics (9090) | /metrics | 15s |
| payment-service, istio-proxy | PodMonitor `payments` | `app in (payment-service,payment-worker)` в `payments` | http-envoy-prom (15090) | /stats/prometheus | 15s |
| payment-worker, приложение | PodMonitor `payments` | `app in (payment-service,payment-worker)` в `payments` | http-metrics (9090) | /metrics | 15s |
| payment-worker, istio-proxy | PodMonitor `payments` | `app in (payment-service,payment-worker)` в `payments` | http-envoy-prom (15090) | /stats/prometheus | 15s |

Релиз `monitoring` выбирает PodMonitor и PrometheusRule по `release=monitoring`. Селекторы пространств имён пустые (`{}`), поиск разрешён во всех пространствах.
[Два PodMonitor](../monitoring/scrape/) ограничивают поиск целевых подов через `namespaceSelector.matchNames`. Отдельный Service для обработчика не нужен.
Самое короткое окно rate составляет 5 минут. При интервале 15 с в него обычно попадает 300 / 15 = 20 измерений при требуемом минимуме 4.

Prometheus обращается по HTTP напрямую к IP пода. От будущих образов из ДЗ 3 требуется отдельный обработчик `/metrics` на `METRICS_ADDR=:9090`. Этот порт не опубликован на входном шлюзе.
Порт Envoy 15090 зарезервирован Istio и исключён из перехвата входящего трафика самим прокси.
Объединение метрик приложений с Envoy отключено, порт 15020 не опрашивается, у шлюза отключена аннотация автоматического сбора.
Каждый endpoint опрашивается одним PodMonitor. Правила S3 выбирают только ряды с меткой цели `metrics_origin="payments-gateway"`, поэтому метрики прокси получателя не удваивают счётчик.

## 4. Проверка статуса и расход бюджета

### SLI

| НФТ из ДЗ 1 | SLO и окно | Бюджет ошибок | Ряд плохих событий и файл правил | Бакет | Алерт | Окна и порог | severity |
| --- | --- | --- | --- | --- | --- | --- | --- |
| S3, доступность API 99,95% за месяц | A3, ≥99,95% за 30 суток | 0,05%, 75 000 | `payments_s3:unavailable_ratio:rate30d`, [monitoring/rules/s3.yaml](../monitoring/rules/s3.yaml) | — | PaymentsS3AvailabilityFastBurn | 1 ч и 5 мин, >14,4× (>0,72%) | page |
| S3, p99 ≤500 мс | L3, ≥99% за 30 суток | 1%, 1 500 000 | `payments_s3:slow_ratio:rate30d`, [monitoring/rules/s3.yaml](../monitoring/rules/s3.yaml) | 500 мс | PaymentsS3LatencyFastBurn | 1 ч и 5 мин, >14,4× (>14,4%) | page |

За 30 суток ожидается 5 000 000 × 30 = 150 000 000 запросов. Абсолютные бюджеты получены умножением этого объёма на 0,0005 и 0,01. В правилах используются доли от фактического трафика.

В точке M1 проектные `pay_api_requests_total` и `pay_api_duration_seconds_bucket` из METRICS заменены на [стандартные метрики Istio](https://istio.io/latest/docs/reference/config/metrics/) входного шлюза.
[Telemetry](https://istio.io/latest/docs/reference/config/telemetry/) присваивает обоим семействам `scenario="S3"` для GET по шаблону `/v1/operations/{id}`. Используется `request.url_path` без строки запроса. Для остальных операций метка равна `other`. Идентификаторы платежей не попадают в метки.

- **Доступность.** Числитель — сумма rate счётчиков `istio_requests_total` для 5xx, перегрузочных 429, таймаутов 408 и обрывов с кодом 0. При отсутствии ряда ошибок числитель равен нулю.
- **Задержка.** Доля плохих событий равна единице минус отношение скорости роста бакета до 500 мс включительно к скорости роста `+Inf` в `istio_request_duration_milliseconds_bucket`. Ответы 408, 504 и обрывы исключены из быстрых даже при коротком ожидании. Это важно для таймаута 350 мс на связи 3c. Порог 500 мс уже есть в [стандартных бакетах Envoy](https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/metrics/v3/stats.proto), менять их не пришлось. Учтены варианты метки `500` и `500.0`.
- **Знаменатели.** Корректность запроса оценивается по коду ответа. Исключены 400, 401, 403 и 422. Бизнес-ответ 404 учитывается как обслуженный запрос. При нулевом трафике отношение неопределённо и порог не превышен.

Сначала вычисляется rate каждого ряда, затем суммы по всем репликам. Так учитываются сбросы счётчиков. Правила за скользящие 30 суток пересчитываются каждый час.
Для алертов каждые 30 с отдельно считаются доли за 1 ч и 5 мин. Порог выбран из условия расхода 2% месячного бюджета за час при равномерном трафике, 0,02 × 30 × 24 = 14,4. Для A3 это 14,4 × 0,0005 = 0,0072, для L3 — 14,4 × 0,01 = 0,144. Оба сравнения соединены `and`. Длинное окно отсеивает короткие всплески, короткое позволяет снять сигнал после восстановления.

Prometheus Operator выбирает `PrometheusRule/payments-s3` по той же метке релиза, формирует файлы групп правил и подключает их к Prometheus. Контейнер перезагрузки применяет обновления. В обоих окружениях предполагается существующий Service `alertmanager` в `monitoring` с портом `web` и API v2. Его адрес задан в `alertingEndpoints`. Второй Alertmanager чарт не устанавливает.

### Хранение

В [prod](../infra/platform/monitoring-values-prod.yaml) срок хранения увеличен с 7 до 32 суток, с запасом 2 суток сверх окна. В [dev](../infra/platform/monitoring-values-dev.yaml) оставлены 7 суток. Там длинный ряд показывает долю по доступной истории. В prod полное окно накопится через 30 суток непрерывного сбора.

Расчёт для регионального тома 100 ГиБ из ДЗ 3 основан на оценке числа рядов. На максимуме есть 15 подов API, 6 обработчиков и 3 шлюза. Закладываю 3500 рядов на каждый из 24 прокси и шлюзов, 500 на каждый из 21 контейнера приложений и 55 500 на платформу и правила. Всего 150 000 рядов. Привожу нагрузку к интервалу 15 с, получаю 10 000 отсчётов/с.

При [оценке Prometheus](https://prometheus.io/docs/prometheus/latest/storage/) в 2 байта на отсчёт блоки за 32 суток займут 10 000 × 86 400 × 32 × 2 / 2³⁰ ≈ 51,5 ГиБ. С запасом 50% на индексы, WAL, активный блок и уплотнение получается 77,25 ГиБ. При этих допущениях том достаточен. После запуска нужно проверить фактический поток по `rate(prometheus_tsdb_head_samples_appended_total[5m])` и заполнение тома. При росте числа рядов оценку нужно обновить.

## 5. Локальная проверка

Из корня репозитория с доступом к реестрам и GitHub выполнить одну команду.

```bash
bash scripts/check.sh
```

Использованы Helm 4.3.3, Terraform 1.17.3, kubeconform 0.8.0, promtool 3.5.0, Python 3.13.7 и PyYAML 6.0.3. Нужны также Bash, curl, tar и shasum. Инструменты доступны через PATH, для Terraform и promtool скрипт также проверяет `.terraform/bin/terraform` и `.tools/promtool` соответственно. Двоичные файлы в Git не входят.

1. [Скрипт](../scripts/check.sh) выполняет `terraform init -backend=false` и `validate` для обоих каталогов инфраструктуры. [Проверка платформы](../scripts/check.py) сверяет tfvars, размещение, ресурсы шлюза, CRD, оператор, селекторы Prometheus, срок хранения и том.
2. Для dev и prod выполняются `helm lint` и `helm template` с Kubernetes 1.34.0 для payment-service, payment-worker, istio-base, istiod, istio-ingressgateway и monitoring. Версии Istio 1.29.2 и kube-prometheus-stack 75.15.1 соответствуют [Terraform](../infra/platform/main.tf). При недоступности репозитория Istio используется архив релиза с проверкой SHA256.
3. `kubeconform -strict` проверяет весь вывод Helm, Argo CD, Telemetry и monitoring. Использованы стандартный каталог kubeconform для Kubernetes 1.34.0 и [OpenAPI Kubernetes](https://github.com/kubernetes/kubernetes/blob/v1.34.0/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json) для определения CRD. [Подготовка схем](../scripts/check_operations.py) извлекает OpenAPI из CRD чартов Istio и Prometheus Operator 0.83.0, а также [Argo CD 3.2.3](https://github.com/argoproj/argo-cd/tree/v3.2.3/manifests/crds). Типы без схем не пропускаются.
4. Из каждого PrometheusRule извлекается `spec` для `promtool check rules`. Ошибки линтера фатальны. Только для штатной группы kube-apiserver-availability проверяется синтаксис без проверки дубликатов, поскольку чарт использует одно имя `code_verb:apiserver_request_total:increase1h` с непересекающимися фильтрами кодов 2xx–5xx. [Тесты promtool](../scripts/tests/s3.test.yaml) проверяют обе доли, отбор трафика, таймауты, отсутствие запросов и срабатывание только при одновременном превышении в двух окнах.

Проверено 133 ресурса в dev и 137 в prod без пропусков. В каждом окружении проверено 239 правил платформы и 8 правил S3. Кластер не запускался. Адреса кластеров условные. Для развёртывания нужны зарегистрированные в Argo CD кластеры, содержимое работы в `main`, параметры и секреты из ДЗ 3, образы с указанным портом метрик и доступный Alertmanager. Фактический сбор, уведомления и расход диска локальная проверка не измеряет.
