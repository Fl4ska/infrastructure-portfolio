# Runbook — порт отвечает, nginx не запустился

Цель — отличить доступный TCP-порт от правильной службы. На выделенной VM старт nginx блокирует временный диагностический процесс, который держит порт 18080 и обслуживает пустой каталог. Сценарий не использует чужие процессы и не применяется к обычным серверам.

## Подготовка учебного отказа

Из каталога лаборатории с установленным контроллером и здоровой VM можно выполнить весь сценарий:

```bash
bash tests/diagnose-conflict.sh "$VM"
```

Для ручного прохождения сначала проверьте с контроллера `HTTP 200` и ожидаемую ревизию командой `curl` ниже. Затем в сессии `ssh -F "$VM/ssh_config" portfolio-vm` убедитесь, что `systemctl cat portfolio-port-conflict.service` не находит unit. Создайте отказ только на этой VM.

```bash
sudo systemctl stop portfolio-nginx.service
sudo systemd-run --collect --unit=portfolio-port-conflict --property=DynamicUser=yes \
  --property=RuntimeDirectory=portfolio-port-conflict /usr/bin/python3 -m http.server 18080 \
  --bind 0.0.0.0 --directory /run/portfolio-port-conflict
sudo systemctl start portfolio-nginx.service
```

Подождите несколько секунд и проверьте состояние unit. При конфликте он перейдёт в `failed`. С `Type=exec` команда запуска может вернуть 0 после старта процесса, ещё до попытки bind. При неполном упражнении сначала остановите созданный вами тестовый unit и восстановите nginx по последнему шагу ниже.

## Последовательность расследования

По умолчанию контроллер пробрасывает тот же порт 18080. При ином пробросе измените только порт в запросе с контроллера. `portfolio.test` передаётся как Host, DNS для него не требуется.

| Шаг | Команда и где выполнять | Ожидание и следующее действие |
|---|---|---|
| 1. Воспроизвести симптом | Контроллер: `curl --noproxy '*' -si --max-time 5 -H 'Host: portfolio.test' http://127.0.0.1:18080/healthz` | Нормально 200 и строка `portfolio-nginx revision=…`. 404 означает, что кто-то принял HTTP, но нужный маршрут или сервер не подтвердился. Timeout или отказ соединения требуют той же проверки unit и слушателя. |
| 2. Проверить состояние systemd | VM: `systemctl status portfolio-nginx.service --no-pager` | После инъекции ожидается `failed`. При `active` проверьте принадлежность слушателя и Host. |
| 3. Найти первичную ошибку запуска | VM: `sudo journalctl -b -u portfolio-nginx.service -n 30 --no-pager` | Ожидается `Address already in use` при bind. Если журнал показывает синтаксическую ошибку, проверьте `sudo nginx -t -c /etc/portfolio-nginx/live.conf` до повторного запуска. |
| 4. Проверить процесс службы | VM: `systemctl show -p MainPID -p ExecMainStatus portfolio-nginx.service` и `ps -C nginx -o pid,ppid,comm` | У отказавшего unit нет действующего master PID. Если процесс nginx существует, сопоставьте его PID с unit и сокетом. |
| 5. Установить владельца TCP-порта | VM: `sudo ss -H -ltnp 'sport = :18080'` и `systemctl show -p MainPID portfolio-port-conflict.service` | В учебном отказе слушатель принадлежит `python3`, PID связан с тестовым unit. Если владелец другой, зафиксируйте его и не завершайте неизвестный процесс. |
| 6. Проверить ответ внутри VM | VM: `curl --noproxy '*' -si --max-time 5 -H 'Host: portfolio.test' http://127.0.0.1:18080/healthz` | Локально тоже 404. Если локально 200, а снаружи результат другой, проверяйте проброс, адрес и Host контроллера. |
| 7. Сопоставить наблюдения | Сравнить шаги 1 и 6 с ошибкой bind и владельцем сокета | 404 с обеих сторон и PID `python3` локализуют сбой в конкуренции за порт в госте. Проброс доставил запрос. |
| 8. Убрать известный учебный процесс | VM: `sudo systemctl stop portfolio-port-conflict.service`, затем `sudo ss -H -ltnp 'sport = :18080'` | После остановки тестового unit порт свободен. Другой владелец требует отдельной проверки. |
| 9. Запустить nginx | VM: `sudo systemctl reset-failed portfolio-nginx.service`, затем `sudo systemctl start portfolio-nginx.service` | Если старт снова неудачен, сохраните новый журнал и повторите проверку сокета. |
| 10. Подтвердить восстановление | Повторить `systemctl is-active`, `ss` и оба HTTP-запроса | Нужно `active`, владелец сокета nginx и HTTP 200 с нужной ревизией с обеих сторон. |

Для воспроизводимого доказательства запишите только итог статуса, фрагмент сообщения bind, имя владельца и два кода HTTP до и после. [Доказательства локального теста](../evidence/README.md)
