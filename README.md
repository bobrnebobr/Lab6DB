# Лаба 6. Партиционирование и шардирование

## Часть 1. Партиционирование

Создадим следующую таблицу:
```sql
create table logs (
    id serial primary key,
    created_at timestamptz not null default (now() at time zone 'utc'),
    level text not null,
    message text not null
);
```

Логи быстро растут. Разбивать их следуюет через RANGE по datetime created_at, так как удобно будет удалять старые данные, все равно самые актуальные нужны, и в данном случае как будто это самый логичный вариант (можно хранить еще по значениям конкретным по уровням, но это все равно странно)

## 2. Создание партиционированной таблицы

Создадим партиционированную таблицу по промежуткам времени:
```sql
CREATE TABLE logs_new (
    id integer NOT NULL,
    created_at timestamptz NOT NULL DEFAULT (now() at time zone 'utc'),
    level text NOT NULL,
    message text NOT NULL
) PARTITION BY RANGE (created_at);
```

Создадим так 3 самые актуальные партиции:
```sql
CREATE TABLE logs_y2025_m11 PARTITION OF logs_new
    FOR VALUES FROM ('2025-11-01') TO ('2025-12-01');

CREATE TABLE logs_y2025_m12 PARTITION OF logs_new
    FOR VALUES FROM ('2025-12-01') TO ('2026-01-01');

CREATE TABLE logs_y2026_m01 PARTITION OF logs_new
    FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');
```

Создадим индекс:
```sql
CREATE UNIQUE INDEX idx_logs_new_pk ON logs_new (id, created_at);
```

## 3. Настройка копирования

Код для триггера:
```sql
CREATE OR REPLACE FUNCTION sync_logs_to_new()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO logs_new (id, created_at, level, message)
    VALUES (NEW.id, NEW.created_at, NEW.level, NEW.message)
    ON CONFLICT (id, created_at) DO NOTHING;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_copy_to_new
AFTER INSERT ON logs
FOR EACH ROW EXECUTE FUNCTION sync_logs_to_new();
```

При проверке обнаруживается, что сейчас данные действительно добавляются в две таблицы:
```sql
INSERT INTO logs (level, message)
VALUES ('INFO', 'test message');

SELECT * FROM logs;
SELECT * FROM logs_new;
```

## 4. Перенос данных

Код для переноса:
```sql
INSERT INTO logs_new (id, created_at, level, message)
SELECT id, created_at, level, message 
FROM logs
ON CONFLICT (id, created_at) DO NOTHING;
```

## 5. Восстановление индексов, constraint и т.д.

Код:
```sql
CREATE INDEX CONCURRENTLY idx_logs_y2025_m11_level ON logs_y2025_m11 (level);
CREATE INDEX CONCURRENTLY idx_logs_y2025_m12_level ON logs_y2025_m12 (level);
CREATE INDEX CONCURRENTLY idx_logs_y2026_m01_level ON logs_y2026_m01 (level);
CREATE INDEX idx_logs_new_level ON logs_new (level);
ALTER TABLE logs_new 
ADD CONSTRAINT msg_min_length CHECK (length(message) > 0) NOT VALID;
ALTER TABLE logs_new VALIDATE CONSTRAINT msg_min_length;
```

## 6. проверка целостности данных

```sql
SELECT count(*) AS total_count, sum(id) AS id_checksum FROM logs;
SELECT count(*) AS total_count, sum(id) AS id_checksum FROM logs_new;
```

Как и ожидалось, количество записей в обоих таблицах одинаково

## 7. Перенос записи на новую таблицу

Код транзакции:
```sql
SELECT seq.relname
FROM pg_class seq
JOIN pg_sequence ps ON seq.oid = ps.seqrelid
JOIN pg_depend d ON d.objid = seq.oid
JOIN pg_class tbl ON d.refobjid = tbl.oid
WHERE tbl.relname = 'logs'; 

BEGIN;

LOCK TABLE logs IN ACCESS EXCLUSIVE MODE;
LOCK TABLE logs_new IN ACCESS EXCLUSIVE MODE;

ALTER TABLE logs_new ALTER COLUMN id SET DEFAULT nextval('logs_id_seq');

ALTER SEQUENCE logs_id_seq OWNED BY logs_new.id;

ALTER TABLE logs RENAME TO logs_old;
ALTER TABLE logs_new RENAME TO logs;

COMMIT;
```

Результат: ![img_1.png](img_1.png)

Как мы видим, все прошлом успешно, данные перенеслись, данные идентичны

## 8. Удаление

При проверке данных данные оказались размещены только в новой таблице, следовательно можно приступать к удалению

```sql
DROP TABLE logs_old;
DROP FUNCTION sync_logs_to_new CASCADE;
```

## Ответы на вопросы:

- патриция - дочерняя таблица, которая наследует структуру родителя и содержит часть данных, соответствующих критерию. Сама родительская таблица становится объединением таких патриций
- во-первых, иногда если мы умно настроим для них критерий, то при запросах бд будет сканировать только нужны и мы увеличим производеитльность. Во-вторых, это удобно
- лучше дропать, так как эта операция на уровне файловой системы, не создает дополнительне зависимости (WAL и т.д.)

# 2. Шардирование

## 1. поднятие кластера

```sql
SELECT * FROM citus_add_node('worker1', 5432);
SELECT * FROM citus_add_node('worker2', 5432);
```

Сразу после настройки docker-compose выполнено

## 2. Распределение таблицы

```sql
create table users (
    id bigserial, 
    user_id bigint not null,
    name text not null,
    created_at timestamptz not null default (now() at time zone 'utc'),
    primary key (user_id, id) 
);
select create_distributed_table('users', 'user_id');
```

Проверка распределения
```sql
-- Вставляем данные с разными user_id
INSERT INTO users (user_id, name) VALUES (1, 'Ivan'), (100, 'Petr'), (500, 'Alex');

-- Проверяем физические шарды (бакеты)
SELECT * FROM citus_shards;
```

![img_2.png](img_2.png)

Успешно!

## Ответы на вопросы:
- принцип шадрирования - разделение одной таблицы по горизонтали и хранение их на разных серверах для масштабирования
- у поля должно быть много уникальных значений (иначе оно все скопится на одном шарде)
- если шадрировать по полю Gender, то у нас будет всего 2 рабочих шарда, а значит 2 сервера будут перегружены, пока остальные простаивать
- запросы без указания ключа в WHERE. координатор ждет ответов от всех узлов сети, а значит ожидаем нагрузку на сеть и соотв задержки
- когда данных слишком много или необходимо мощные вычислительные ресурсы на выполнение транзакций# Lab6DB
