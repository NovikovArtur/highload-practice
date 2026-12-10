-- PostgreSQL 16+. Схема и каталог SQL-шаблонов; :name — bind-параметры,
-- а не строковая подстановка. Все суммы BIGINT в копейках, валюта RUB.
-- Primary принимает все чтения и записи. synchronous_commit=on,
-- synchronous_standby_names='ANY 1 (az_b, az_c)'; реплики в разных AZ.
CREATE TABLE merchants (
    id uuid PRIMARY KEY,
    available bigint NOT NULL DEFAULT 0 CHECK (available >= 0),
    reserved bigint NOT NULL DEFAULT 0 CHECK (reserved >= 0),
    payouts_enabled boolean NOT NULL DEFAULT false,
    webhook_url text NOT NULL
);
CREATE TABLE operations (
    id uuid PRIMARY KEY,
    merchant_id uuid NOT NULL REFERENCES merchants(id),
    kind text NOT NULL CHECK (kind IN ('payment','refund','payout')),
    payment_id uuid REFERENCES operations(id),
    amount bigint NOT NULL CHECK (amount > 0 AND amount <= 1000000000000),
    currency text NOT NULL DEFAULT 'RUB' CHECK (currency = 'RUB'),
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','succeeded','failed')),
    idempotency_key uuid NOT NULL,
    request_hash text NOT NULL,
    order_id varchar(128),
    checkout_url text,
    refund_reserved bigint NOT NULL DEFAULT 0 CHECK (refund_reserved >= 0),
    refunded bigint NOT NULL DEFAULT 0 CHECK (refunded >= 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (merchant_id, idempotency_key),
    CHECK (refunded + refund_reserved <= amount),
    CHECK ((kind = 'refund') = (payment_id IS NOT NULL))
);
CREATE INDEX operations_merchant_time ON operations(merchant_id, created_at DESC);
CREATE TABLE provider_events (
    event_id uuid PRIMARY KEY,
    operation_id uuid NOT NULL REFERENCES operations(id),
    body_hash text NOT NULL,
    received_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE ledger (
    operation_id uuid PRIMARY KEY REFERENCES operations(id),
    merchant_id uuid NOT NULL REFERENCES merchants(id),
    delta bigint NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE outbox (
    id uuid PRIMARY KEY,
    operation_id uuid NOT NULL REFERENCES operations(id),
    kind text NOT NULL CHECK (kind IN ('provider','merchant')),
    payload jsonb NOT NULL,
    state text NOT NULL DEFAULT 'ready' CHECK (state IN ('ready','leased','done','blocked')),
    available_at timestamptz NOT NULL DEFAULT now(),
    lease_token uuid,
    lease_until timestamptz,
    attempts integer NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now(),
    done_at timestamptz,
    UNIQUE (operation_id, kind)
);
CREATE INDEX outbox_ready ON outbox(available_at) WHERE state = 'ready';
CREATE INDEX outbox_expired ON outbox(lease_until) WHERE state = 'leased';

-- Q1 acceptOperation: S1/S4/S5, связь 4a/4d/4e.
-- ОДНА транзакция READ COMMITTED; приложение выбирает нужные ветви.
BEGIN;
-- Блокировка продавца первая во всех денежных транзакциях, включая Q2.
SELECT * FROM merchants WHERE id = :merchant_id FOR UPDATE;
SELECT * FROM operations
 WHERE merchant_id = :merchant_id AND idempotency_key = :idempotency_key;
-- Если найдено: сравнить hash канонического тела (включая вид операции).
-- Совпало => COMMIT и вернуть сохранённую операцию; иначе ROLLBACK / 409.
-- Только S4: блокируем исходный платёж; чужой/несуществующий => 404.
SELECT * FROM operations WHERE id = :payment_id
 AND merchant_id = :merchant_id AND kind = 'payment' FOR UPDATE;
-- Только S4: платёж должен быть succeeded; иначе ROLLBACK / 409.
UPDATE operations SET refund_reserved = refund_reserved + :amount
 WHERE id = :payment_id AND status = 'succeeded'
 AND amount - refunded - refund_reserved >= :amount;
-- Для S4 UPDATE обязан затронуть 1 строку, иначе ROLLBACK / 409.
-- Только S4/S5. Для S5 дополнительно проверяется payouts_enabled=true
-- на уже заблокированной строке продавца; иначе ROLLBACK / 409.
UPDATE merchants SET available = available - :amount, reserved = reserved + :amount
 WHERE id = :merchant_id AND available >= :amount;
-- Для S4/S5 UPDATE обязан затронуть 1 строку, иначе полный ROLLBACK / 409.
INSERT INTO operations(id, merchant_id, kind, payment_id, amount,
 idempotency_key, request_hash, order_id)
 VALUES (:id, :merchant_id, :kind, :payment_id, :amount,
 :idempotency_key, :request_hash, :order_id);
-- payload целиком соответствует ProviderCommand.schema.json.
INSERT INTO outbox(id, operation_id, kind, payload)
 VALUES (:task_id, :id, 'provider', :payload::jsonb);
COMMIT;
-- Только после успешного COMMIT возвращается 202; при неизвестном результате
-- клиент повторяет тот же ключ. Начисление денег здесь не выполняется.

-- Q2 applyProviderEvent: S2, связь 4b, одна транзакция.
-- Подпись и timestamp проверены до начала; merchant_id берётся из операции,
-- сверяется с подписанным телом. Единый порядок locks: merchant, payment, operation.
BEGIN;
SELECT * FROM merchants WHERE id = :merchant_id FOR UPDATE;
SELECT * FROM operations WHERE id = :payment_id FOR UPDATE; -- только refund
SELECT * FROM operations WHERE id = :operation_id AND merchant_id = :merchant_id FOR UPDATE;
SELECT * FROM provider_events WHERE event_id = :event_id;
-- Совпавший event_id + body_hash => COMMIT, вернуть текущее состояние без изменений.
-- Несовпадение hash, kind, currency, amount или противоречащий конечный статус => 409.
-- Если операция уже в том же конечном состоянии, можно сохранить новый event_id,
-- но баланс, ledger, outbox повторно НЕ изменяются. Ниже только pending -> terminal.
INSERT INTO provider_events(event_id, operation_id, body_hash)
 VALUES (:event_id, :operation_id, :body_hash);
-- Succeeded payment:
UPDATE merchants SET available = available + :amount WHERE id = :merchant_id;
-- Succeeded refund/payout (вместо предыдущего UPDATE):
UPDATE merchants SET reserved = reserved - :amount WHERE id = :merchant_id;
-- Failed refund/payout (вместо двух предыдущих UPDATE):
UPDATE merchants SET reserved = reserved - :amount, available = available + :amount
 WHERE id = :merchant_id;
-- Failed payment: баланс не меняется.
-- Для refund при любом конечном результате:
UPDATE operations SET refund_reserved = refund_reserved - :amount,
 refunded = refunded + CASE WHEN :status = 'succeeded' THEN :amount ELSE 0 END
 WHERE id = :payment_id;
-- Только succeeded: delta=+amount для payment, -amount для refund/payout.
INSERT INTO ledger(operation_id, merchant_id, delta)
 VALUES (:operation_id, :merchant_id, :signed_amount);
UPDATE operations SET status = :status WHERE id = :operation_id;
-- payload соответствует MerchantNotification.schema.json, event_id стабилен.
INSERT INTO outbox(id, operation_id, kind, payload)
 VALUES (:task_id, :operation_id, 'merchant', :payload::jsonb);
COMMIT;
-- Q2 возвращает 200 только после COMMIT. Все выбранные ветви атомарны.

-- Q3 getOperation: S3, связь 4c. Приложение проверяет scope покупателя по id.
SELECT id, kind, status, amount, currency, checkout_url, created_at
 FROM operations WHERE id = :id AND merchant_id = :merchant_id;

-- Перед запуском worker после DR обязательны fencing старого региона и сброс
-- payouts_enabled=false у всех продавцов. Отправка уже захваченных задач также
-- блокируется глобальным DR gate; восстановленные lease не обходят запрет.
-- Q4 claimTask: связь 5a. Один SQL round-trip, 1 задача, lease 30 секунд.
-- Worker делает максимум 2 пустых опроса/сек СУММАРНО на весь пул;
-- при непустом результате сразу забирает следующую задачу с bounded concurrency.
WITH candidate AS (
 SELECT o.id FROM outbox o
 JOIN operations op ON op.id = o.operation_id
 JOIN merchants m ON m.id = op.merchant_id
 WHERE ((o.state = 'ready' AND o.available_at <= now())
    OR (o.state = 'leased' AND o.lease_until < now()))
 AND (o.kind <> 'provider' OR op.kind <> 'payout' OR m.payouts_enabled)
 ORDER BY o.available_at FOR UPDATE OF o SKIP LOCKED LIMIT 1
)
UPDATE outbox o SET state = 'leased', lease_token = :lease_token,
 lease_until = now() + interval '30 seconds', attempts = attempts + 1
 FROM candidate c WHERE o.id = c.id
 RETURNING o.*;

-- Q5 finishTask: связь 5b. Результат HTTP не меняет финансовый статус.
BEGIN;
SELECT * FROM outbox WHERE id = :task_id AND state = 'leased'
 AND lease_token = :lease_token FOR UPDATE;
-- Нет строки => устаревший worker, полный ROLLBACK, без записи URL.
-- Только успешный submitOperation для payment; checkout URL проверен по allowlist.
UPDATE operations SET checkout_url = :checkout_url
 WHERE id = :operation_id AND kind = 'payment' AND :checkout_url IS NOT NULL;
UPDATE outbox SET state = :next_state, available_at = :retry_at,
 done_at = CASE WHEN :next_state = 'done' THEN now() ELSE NULL END,
 lease_until = NULL, lease_token = NULL WHERE id = :task_id;
COMMIT;
-- next_state: done при 2xx; ready при сетевой ошибке/429/5xx;
-- blocked при постоянной 4xx. Резерв НЕ освобождается по таймауту/HTTP 4xx:
-- только подписанный конечный event или ручная сверка могут завершить операцию.
-- Повтор Q5 после потерянного COMMIT видит отсутствующий lease и является no-op.

-- Q6 purgeDelivered: ежедневное обслуживание, вне сценарного RPS.
-- Удалять только done, порциями до 10000; считать фактический maintenance отдельно.
DELETE FROM outbox WHERE id IN (SELECT id FROM outbox WHERE state='done'
 AND done_at < now() - interval '7 days' LIMIT 10000);
