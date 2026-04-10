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
- умеет условно настраивать per-table autovacuum только для hot 1C таблиц:
  - `autovacuum_vacuum_scale_factor = 0.01`
  - `autovacuum_vacuum_insert_threshold = 500`
  - `autovacuum_vacuum_insert_scale_factor = 0.01`
  - `autovacuum_analyze_scale_factor = 0.02`
- не ослабляет уже более агрессивные настройки
- использует `vacuumdb --skip-locked --no-truncate`
- добавляет `--analyze` только когда это действительно нужно
- ограничивает межтабличный параллелизм и budget parallel workers
- пишет итоговые строки `VACUUMED: ...`

## Установка
```bash
chmod 750 vacuumdb_1c_runner.sh install_vacuumdb_1c.sh uninstall_vacuumdb_1c.sh
chmod 640 vacuumdb-1c.conf
chmod 644 vacuumdb-1c.service vacuumdb-1c.timer vacuumdb-1c.logrotate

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
