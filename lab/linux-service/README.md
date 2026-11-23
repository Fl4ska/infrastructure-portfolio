# Linux Infrastructure Lab

Ansible устанавливает nginx через SSH на выделенную Ubuntu VM. В лаборатории можно увидеть, как валидный для nginx конфиг возвращает HTTP 503, как Ansible обнаруживает сбой и как проверяет HTTP 200 после восстановления. Отдельный сценарий расследует конфликт порта по systemd, journald, процессу, слушателю и HTTP с двух сторон. [Результаты прогонов](evidence/README.md)

## Архитектура

```text
Контроллер Linux/WSL2
  Ansible + OpenSSH  →  localhost:22222  →  QEMU NAT  →  VM sshd:22
  Ansible uri + curl →  localhost:18080  →  QEMU NAT  →  VM nginx:18080
```

QEMU запускает одну Ubuntu 24.04 amd64 VM с 2 vCPU, 1536 МиБ RAM и отдельным qcow2-слоем над проверенным образом. На контроллере оба проброса слушают только IPv4 loopback. Исходящий NAT гостя нужен для публичных репозиториев Ubuntu. Cloud-init создаёт отдельного пользователя `portfolio` с sudo внутри гостя. Для каждой VM генерируются отдельные ключи клиента и хоста. SSH сверяет заранее закреплённый ключ хоста, отключает агент и использует локальный файл настроек. Перед изменениями Ansible проверяет тип виртуализации, ОС, systemd и маркер конкретной VM.

Ресурсы стенда в госте — `portfolio-nginx.service`, `/run/portfolio-nginx.pid` и `/etc/portfolio-nginx/`. Пакетная служба `nginx.service` на выделенном госте остановлена и отключена, поэтому порт открывает только отдельный unit. Vhost `portfolio.test` отвечает на `/healthz` кодом и телом с уникальной ревизией. Запрос с другим Host получает 421. На контроллере диск, консоль, inventory, ключи и сырые логи находятся в приватном каталоге вне репозитория.

### Что происходит при изменении

1. Ansible рендерит кандидата в `candidate.conf`. Сам nginx проверяет его до замены `live.conf`.
2. При существующем live Ansible подтверждает его синтаксис и ответ текущей ревизии через systemd, TCP и HTTP. Только после этого сохраняет исходные байты в `previous.conf`.
3. Ansible применяет проверенный файл и запускает или перезагружает конфигурацию службы. Проверяет MainPID, владельца ожидаемого слушателя, доступность TCP с контроллера, нужный Host, код HTTP и ревизию.
4. Если прикладная проверка не проходит, Ansible проверяет и восстанавливает `previous.conf`, перечитывает конфигурацию и повторяет полный контроль. Исходный deploy возвращает ошибку даже после успешного восстановления. При неудачной первой установке без live Ansible останавливает и отключает выделенный unit и удаляет новый live-файл. Пакеты, unit и staging остаются для диагностики.

## Воспроизведение с нуля

Нужны Linux amd64 или Ubuntu в WSL2, Bash, QEMU с `qemu-img`, `cloud-localds`, OpenSSH, curl, GnuPG и доверенный Ubuntu Cloud Image keyring в `/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg`. Для контроллера используйте Python 3.14 с `venv` и Ansible Core 2.21.3 из `requirements.txt`. На подготовку гостя и образа выделите несколько ГиБ свободного места. Аппаратное ускорение не требуется. Пакеты контроллера и гостя устанавливаются из публичных источников.

В Linux-оболочке из корня репозитория:

```bash
cd lab/linux-service
umask 077
LAB_RUNTIME="$(mktemp -d -- /var/tmp/portfolio-linux.XXXXXXXX)"
python3.14 -m venv "$LAB_RUNTIME/venv"
source "$LAB_RUNTIME/venv/bin/activate"
python -m pip install -r requirements.txt
```

На Ubuntu 26.04 amd64 без установленного QEMU выполните следующие две команды. Они используют доступные индексы APT и распаковывают пакеты в приватный каталог без установки в систему. Если QEMU и cloud-localds уже установлены, переходите к созданию VM.

```bash
bash scripts/portable-qemu.sh "$LAB_RUNTIME/tools"
source "$LAB_RUNTIME/tools/env.sh"
```

Создайте гостя. Скрипт проверяет подпись и SHA-256 фиксированного Ubuntu-образа. Если локальные порты заняты, укажите свободные `LAB_SSH_PORT` и `LAB_HTTP_PORT` только для вызова `create`. В госте TCP-порт остаётся 18080, а фактические адреса и порты применяемого стенда находятся в сгенерированном inventory.

```bash
bash scripts/vm.sh fetch "$LAB_RUNTIME/image"
VM="$LAB_RUNTIME/vm"
bash scripts/vm.sh create "$VM" "$LAB_RUNTIME/image"
bash scripts/vm.sh wait "$VM"
```

`inventory.example.ini` показывает структуру. Используйте `$VM/inventory.ini`, который генератор заполняет маркером VM, портами и ссылкой на отдельный SSH config. Для ручной проверки SSH используйте `ssh -F "$VM/ssh_config" portfolio-vm`.

### Полная проверка

Прогон ниже начинается с чистой VM. Он проверяет первый deploy, повтор с `changed=0`, отказ синтаксиса, HTTP 503 и автоматическое восстановление, успешное обновление, явный и повторный rollback, невалидный backup, конфликт TCP-порта и отсутствие SSH. Для повторения всего набора остановите первую VM и создайте новую в другом пустом каталоге от того же проверенного образа. Один каталог соответствует одному гостю.

```bash
bash tests/static.sh
bash tests/acceptance.sh "$VM"
```

Успешный acceptance завершается строкой `PASS all Linux VM acceptance checks`. Искусственно вызванные ошибки самих playbooks проверяются по коду возврата, задаче и наблюдаемому состоянию. Полная VM-приёмка запускается вручную. Отдельный GitHub Actions workflow выполняет быстрые проверки и синтаксис.

Дополнительный тест предназначен для отдельной чистой VM. Он подаёт HTTP 503 при первой установке и проверяет, что без backup остановлен unit и удалён новый live-файл.

```bash
bash tests/first-install-failure.sh "$VM"
```

### Ручные команды

Для ручной последовательности начните с чистой VM вместо полного acceptance. Следующие два deploy должны завершиться ошибкой с указанной причиной. После каждого проверьте, что ответ снова или по-прежнему содержит `revision=v1`. Для нестандартного проброса подставьте порт контроллера из inventory.

```bash
ansible-playbook -i "$VM/inventory.ini" deploy.yml
ansible-playbook -i "$VM/inventory.ini" deploy.yml
curl --noproxy '*' -fsS -H 'Host: portfolio.test' http://127.0.0.1:18080/healthz

ansible-playbook -i "$VM/inventory.ini" deploy.yml -e lab_revision=v2 -e lab_fault=syntax
ansible-playbook -i "$VM/inventory.ini" deploy.yml -e lab_revision=v2 -e lab_fault=http503

ansible-playbook -i "$VM/inventory.ini" deploy.yml -e lab_revision=v2
ansible-playbook -i "$VM/inventory.ini" rollback.yml
ansible-playbook -i "$VM/inventory.ini" rollback.yml
bash tests/diagnose-conflict.sh "$VM"
```

После `syntax` ожидается ошибка `unknown directive` на нативном `nginx -t`. После `http503` ожидаются `LAB_HTTP_MISMATCH`, `LAB_DEPLOY_FAILED` и `recovery=restored:v1`. Второй явный rollback должен дать `changed=0`. [Пошаговый runbook конфликта порта](runbooks/service-unavailable.md)

### Остановка и удаление

```bash
bash scripts/vm.sh stop "$VM"
# Для повторного запуска существующего гостя:
bash scripts/vm.sh start "$VM"
bash scripts/vm.sh wait "$VM"
# Для удаления именно этого гостя:
bash scripts/vm.sh destroy "$VM"
```

Остановка отправляет ACPI powerdown через приватный QMP-сокет. При таймауте сохраняются диск и ключи. `destroy` удаляет известные артефакты VM после остановки. Образ, сверка подписи, инструменты и добавленные оператором файлы остаются. Перед ручной очисткой временного корня проверьте, какие каталоги в нём принадлежат вашим прогонам.

## Границы модели

Стенд рассчитан на одного оператора и один Ansible-запуск за раз. Резервируется одна проверенная версия. Проверки и запись разбиты на несколько действий, поэтому при потере SSH или питания внутри операции возможна ручная сверка. После сбоя сравните `live.conf`, `previous.conf`, состояние unit и HTTP, затем примените явный rollback при наличии проверенной копии. Неопределённый или неуспешный rollback остаётся ошибкой. Обычный `--check` здесь отклоняется, поскольку VM-проверки требуют фактического состояния. Для статических проверок используйте `--syntax-check` и `tests/static.sh`.
