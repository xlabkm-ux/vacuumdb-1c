# vacuumdb 1C bundle

## Состав
- `vacuumdb_1c_runner.sh` — основной раннер
- `vacuumdb-1c.conf` — конфиг
- `vacuumdb-1c.service` — systemd unit
- `vacuumdb-1c.timer` — systemd timer (каждые 20 минут)
- `vacuumdb-1c.logrotate` — logrotate policy
- `install_vacuumdb_1c.sh` — установка
- `uninstall_vacuumdb_1c.sh` — удаление

## Что делает раннер
- выбирает “грязные” таблицы по `pg_stat_user_tables`
- умеет условно настраивать per-table autovacuum только для hot 1C таблиц (обоснование значений):
  - `autovacuum_vacuum_scale_factor = 0.01` (1% вместо дефолтных 20%): Таблицы документов и регистров 1С (`_document`, `_inforg`) обновляются крайне интенсивно. При дефолтных 20% накапливается огромный объем мертвых строк (bloat), что приводит к деградации индексов и распуханию базы. 1% заставляет autovacuum срабатывать чаще и отрабатывать быстрее.
  - `autovacuum_vacuum_insert_threshold = 500` (вместо 1000): Сниженный порог для таблиц, в которые преимущественно идет запись (INSERT). Позволяет быстрее освобождать место в Free Space Map (FSM) и обновлять Visibility Map (актуально для быстрой работы index-only scan в 1С).
  - `autovacuum_vacuum_insert_scale_factor = 0.01` (1% вместо 20%): Дополнение к предыдущему параметру, гарантирующее, что при массовых загрузках данных из 1С вакуум триггерится после изменения всего 1% строк.
  - `autovacuum_analyze_scale_factor = 0.02` (2% вместо 10%): Для 1С критически важна актуальная статистика планировщика запросов. Данные в 1С часто имеют перекосы, и устаревшая статистика (при дефолтных 10%) приводит к выбору катастрофически неоптимальных планов (например, Nested Loop вместо Hash Join).
- не ослабляет уже более агрессивные настройки
- использует `vacuumdb --skip-locked --no-truncate`
- добавляет `--analyze` только когда это действительно нужно
- ограничивает межтабличный параллелизм и budget parallel workers
- пишет итоговые строки `VACUUMED: ...`

## Установка
```bash
chmod +x install_vacuumdb_1c.sh uninstall_vacuumdb_1c.sh
```
*(Права доступа для остальных файлов и скрипта раннера инсталлятор настроит автоматически)*

```bash
sudo ./install_vacuumdb_1c.sh --db your_database_name --pg-bin /opt/pgpro/1c-17/bin
```

## Dry-run проверка
```bash
sudo -u postgres /usr/local/sbin/vacuumdb_1c_runner.sh \
  --config /etc/vacuumdb-1c/vacuumdb-1c.conf \
  --dry-run --verbose
```

## Мониторинг
```bash
journalctl -u vacuumdb-1c.timer -f
journalctl -u vacuumdb-1c.service -f
grep VACUUMED /var/log/vacuumdb-1c/vacuumdb-1c.log | tail
tail -f /var/log/vacuumdb-1c/vacuumdb-1c.log
```

## Отключение / удаление
```bash
sudo ./uninstall_vacuumdb_1c.sh
sudo ./uninstall_vacuumdb_1c.sh --purge
```
