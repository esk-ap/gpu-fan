# GPU Fan — управление вентилятором по температуре NVIDIA GPU

Проект автоматически управляет 4-проводным PWM-вентилятором охлаждения видеокарты NVIDIA:
Python-скрипт на Linux-хосте снимает температуры GPU через `nvidia-smi` и отправляет их
по USB-Serial на Arduino с конвертером CH340. Прошивка Arduino выбирает максимальную
температуру из поступивших значений и регулирует ШИМ вентилятора по линейной кривой
с адаптивным повышением мощности при недостаточном охлаждении.

## Состав проекта

| Файл | Назначение |
|------|------------|
| [`send_temperature.py`](send_temperature.py:1) | Хостовая утилита: опрос `nvidia-smi`, автоопределение порта CH340, отправка температур строками CSV и логирование статуса Arduino |
| [`fan_pwm_control/fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:1) | Прошивка Arduino: парсинг температур, расчёт ШИМ 25 кГц, адаптивное повышение мощности, средняя температура за последнюю минуту, задержка снижения выше 50 °C, аварийный режим |
| [`deploy/gpu-fan.service.in`](deploy/gpu-fan.service.in:1) | Шаблон systemd-юнита для запуска утилиты как сервиса |
| [`deploy/install.sh`](deploy/install.sh:1) | Установка и запуск systemd-сервиса (от `root`) |
| [`deploy/uninstall.sh`](deploy/uninstall.sh:1) | Удаление systemd-сервиса (логи сохраняются) |
| [`deploy/flash.sh`](deploy/flash.sh:1) | Автоматическая сборка скетча, прошивка платы, перезапуск сервиса и монитор лога |

## Как это работает

1. [`send_temperature.py`](send_temperature.py:1) периодически (по умолчанию раз в 1 с)
   вызывает `nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits`
   и получает список температур всех GPU, например `45\n52`.
2. Значения объединяются в строку без пробелов (`45,52`) и отправляются в Serial-порт
   Arduino с завершающим `\n` (скорость 9600 бод).
3. Скетч [`fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:1) накапливает
   входящие символы до `\r`/`\n`, разбирает CSV-строку, проверяет каждое значение
   и берёт **максимальную** температуру (самый горячий GPU).
4. Средняя температура за последнюю минуту
   ([`TEMP_AVERAGE_WINDOW_MS`](fan_pwm_control/fan_pwm_control.ino:31) = 60 секунд,
   скользящее окно по значениям максимальной температуры GPU) преобразуется в процент
   мощности вентилятора ([`fanPercentForTemperature()`](fan_pwm_control/fan_pwm_control.ino:93)):

   | Температура | Мощность вентилятора |
   |-------------|----------------------|
   | ≤ 30 °C | 20 % |
   | от 30 °C до 80 °C | линейно от 20 % до 80 % |
   | ≥ 80 °C | 80 % |

   Мощность пересчитывается только при изменении средней температуры более чем на
   **1 °C** ([`TEMP_CONTROL_DEADBAND_C`](fan_pwm_control/fan_pwm_control.ino:29)).
   При повышении или снижении средней температуры ровно на 1 °C мощность не меняется.

5. Если текущая мощность вентилятора меньше **40 %** и средняя температура не снижается
   в течение **10 секунд** ([`TEMP_PLATEAU_WINDOW_MS`](fan_pwm_control/fan_pwm_control.ino:30)),
   мощность увеличивается на **5 %** ([`FAN_BOOST_STEP_PERCENT`](fan_pwm_control/fan_pwm_control.ino:26)).
   Колебания средней температуры в пределах **1 °C** ([`TEMP_NOISE_TOLERANCE_C`](fan_pwm_control/fan_pwm_control.ino:27))
   считаются шумом измерения и не прерывают повышение мощности.
   Затем измерение повторяется ещё на протяжении 10 секунд, пока средняя температура не начнёт
   снижаться или мощность не достигнет порога 40 %. Повышенное значение сохраняется
   как нижняя граница мощности, а кривая может поднять её ещё выше при росте температуры.
6. При средней температуре выше **50 °C** ([`FAN_DECREASE_DELAY_MIN_TEMP_C`](fan_pwm_control/fan_pwm_control.ino:23))
   снижение мощности при падении температуры задерживается на **30 секунд**
   ([`FAN_DECREASE_DELAY_MS`](fan_pwm_control/fan_pwm_control.ino:24)).
   Например, при средней температуре 55 °C мощность составляет 50 %; после падения средней
   температуры до 52 °C она остаётся 50 % ещё 30 секунд, после чего снижается до значения
   для 52 °C (46.4 %). При росте средней температуры мощность увеличивается сразу и линейно.
7. Средняя температура за последнюю минуту пересчитывается при каждом измерении
   и используется для расчёта мощности. Если средняя температура выросла на **3 °C**
   ([`TEMP_AVERAGE_RISE_THRESHOLD_C`](fan_pwm_control/fan_pwm_control.ino:28))
   по сравнению со значением 10 секунд назад, мощность увеличивается дополнительно
   на **5 %** ([`FAN_BOOST_STEP_PERCENT`](fan_pwm_control/fan_pwm_control.ino:26)),
   но не выше 80 %.
8. ШИМ-сигнал 25 кГц формируется таймером Timer1 на пине **D9** через библиотеку
   `TimerOne` ([`setup()`](fan_pwm_control/fan_pwm_control.ino:298)).
9. Если сообщения не поступают более **5 секунд** ([`MESSAGE_TIMEOUT_MS`](fan_pwm_control/fan_pwm_control.ino:32)),
   включается аварийный режим — вентилятор переводится на максимум (80 %) до получения
   следующей корректной строки. Битые строки игнорируются и не сбрасывают таймаут.
10. Каждые 10 секунд ([`STATUS_LOG_INTERVAL_MS`](fan_pwm_control/fan_pwm_control.ino:33))
   Arduino отправляет в Serial строку вида
   `STATUS temperature=38.00C avg_temperature=38.00C fan_power=29.60%`,
   где `avg_temperature` — средняя температура за последнюю минуту.
   Скрипт [`send_temperature.py`](send_temperature.py:1) читает её и записывает в лог
   как `INFO Arduino: STATUS ...`.

Автоопределение порта на хосте ориентируется на USB-конвертер CH340
`VID:PID = 1a86:7523` ([`CH340_VID`](send_temperature.py:21), [`CH340_PID`](send_temperature.py:22)).
Если порт не найден или найдено несколько, можно указать его вручную через `--port`.

## Требования

### Хост (Linux)

- `python3` и библиотека `pyserial` (`pip install pyserial`);
- `nvidia-smi` в `PATH` (драйвер NVIDIA);
- доступ к `/dev/ttyUSB*` (сервис запускается от `root`);
- `systemd` — только для установки в виде сервиса.

### Arduino

- Плата Arduino Uno/Nano (или совместимая с ATmega328P);
- библиотека **TimerOne**;
- USB-Serial конвертер CH340;
- `arduino-cli` для компиляции и прошивки платы с сервера (или Arduino IDE).

## Схема подключения

- Пин **D9** Arduino → вход управления PWM вентилятора (обычно синий провод).
  При необходимости используйте open-collector/open-drain драйвер, как требует вентилятор.
- Arduino и питание вентилятора должны иметь **общую землю (GND)**.
- Питание вентилятора (обычно 12 В) подаётся от отдельного источника, не от Arduino.
- Arduino подключается к хосту по USB (CH340).

Комментарий со схемой также находится в начале скетча:
[`fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:6).

## Прошивка Arduino

Скетч [`fan_pwm_control/fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:1)
можно скомпилировать и загрузить прямо на Linux-сервере с помощью `arduino-cli`.

### 1. Установка arduino-cli

Если `arduino-cli` ещё не установлен:

```bash
curl -fsSL https://raw.githubusercontent.com/arduino/arduino-cli/master/install.sh \
  | sudo BINDIR=/usr/local/bin sh
```

Проверьте установку:

```bash
arduino-cli version
```

### 2. Установка ядра Arduino AVR и библиотеки TimerOne

```bash
arduino-cli core update-index
arduino-cli core install arduino:avr
arduino-cli lib install TimerOne
```

Проверка установленных пакетов:

```bash
arduino-cli core list
arduino-cli lib list
```

В списке должны присутствовать ядро `arduino:avr` и библиотека `TimerOne`.

### 3. Компиляция скетча

Выполните из корня проекта:

```bash
arduino-cli compile --fqbn arduino:avr:uno fan_pwm_control
```

Для Arduino Nano:

```bash
arduino-cli compile --fqbn arduino:avr:nano fan_pwm_control

# Для Nano с китайским клоном и старым загрузчиком
arduino-cli compile --fqbn arduino:avr:nano:cpu=atmega328old fan_pwm_control
```

### 4. Прошивка платы

Перед загрузкой остановите systemd-сервис, чтобы он не занимал Serial-порт
(если сервис ещё не установлен, ошибку можно игнорировать):

```bash
sudo systemctl stop gpu-fan 2>/dev/null || true
```

Определите порт Arduino с CH340:

```bash
ls -l /dev/ttyUSB*
arduino-cli board list
```

Загрузите прошивку в порт `/dev/ttyUSB0`:

```bash
arduino-cli upload -p /dev/ttyUSB0 --fqbn arduino:avr:uno fan_pwm_control
```

Для Arduino Nano:

```bash
arduino-cli upload -p /dev/ttyUSB0 --fqbn arduino:avr:nano fan_pwm_control

# Для Nano со старым загрузчиком
arduino-cli upload -p /dev/ttyUSB0 --fqbn arduino:avr:nano:cpu=atmega328old fan_pwm_control
```

После прошивки запустите сервис снова:

```bash
sudo systemctl start gpu-fan
```

Если `arduino-cli upload` не может открыть порт из-за прав доступа, добавьте
пользователя в группу `dialout` и перезайдите в систему:

```bash
sudo usermod -aG dialout "$USER"
```

Также можно прошить плату из Arduino IDE: установите библиотеку `TimerOne`
через менеджер библиотек, откройте скетч, выберите плату Uno/Nano и порт CH340.

### 5. Автоматическая пересборка, прошивка и мониторинг лога

Скрипт [`deploy/flash.sh`](deploy/flash.sh:1) автоматизирует весь цикл:
собирает скетч, останавливает `gpu-fan.service`, загружает прошивку, запускает
сервис снова и открывает монитор лога (`tail -n 20 -F /var/log/gpu-fan.log`).

Запускайте от пользователя, входящего в группу `dialout` (скрипт сам использует
`sudo` для `systemctl` и `tail`):

```bash
./deploy/flash.sh
```

Примеры с параметрами:

```bash
# Указать конкретный порт
./deploy/flash.sh --port /dev/ttyUSB0

# Arduino Nano со старым загрузчиком
./deploy/flash.sh --fqbn arduino:avr:nano:cpu=atmega328old

# Не запускать монитор лога после прошивки
./deploy/flash.sh --no-follow
```

Параметры скрипта: `--port`, `--fqbn`, `--log`, `--no-follow`, `--help`.
Если порт не указан и в системе найден ровно один `/dev/ttyUSB*`, он определяется
автоматически. При ошибке загрузки сервис будет запущен повторно через `trap`,
если он был остановлен.

## Ручной запуск на хосте

Перед запуском установите зависимость:

```bash
python3 -m pip install pyserial
```

Запуск с автоопределением порта CH340:

```bash
python3 send_temperature.py
```

Параметры командной строки:

| Параметр | По умолчанию | Описание |
|----------|--------------|----------|
| `--port` | автоопределение CH340 | Явное имя Serial-порта, например `/dev/ttyUSB0` |
| `--baud` | `9600` | Скорость Serial-порта (должна совпадать с прошивкой) |
| `--interval` | `1.0` | Интервал отправки в секундах (должен быть > 0) |

Примеры:

```bash
# Явно задать порт и интервал
python3 send_temperature.py --port /dev/ttyUSB0 --interval 0.5

# Другая скорость (необходимо синхронно изменить SERIAL_BAUD в прошивке)
python3 send_temperature.py --baud 115200
```

Переменные окружения:

| Переменная | По умолчанию | Описание |
|------------|--------------|----------|
| `GPU_FAN_LOG_FILE` | `/var/log/gpu-fan.log` | Путь к файлу лога (ротация: 1 МБ × 3 файла) |
| `GPU_FAN_LOG_LEVEL` | `INFO` | Уровень логирования (`DEBUG`, `INFO`, `WARNING`, `ERROR`) |

Если файл лога недоступен для записи, сообщения выводятся в `stderr`.

## Установка как systemd-сервис

Скрипт [`deploy/install.sh`](deploy/install.sh:1) проверяет наличие `systemctl`, `python3`,
`pyserial` и `nvidia-smi`, подставляет пути в шаблон юнита, устанавливает
`/etc/systemd/system/gpu-fan.service`, создаёт `/var/log/gpu-fan.log`
и запускает сервис.

```bash
sudo ./deploy/install.sh
```

Управление сервисом:

```bash
systemctl status gpu-fan      # состояние
journalctl -u gpu-fan -f      # журнал systemd
tail -f /var/log/gpu-fan.log  # файловый лог
systemctl restart gpu-fan     # перезапуск
systemctl stop gpu-fan        # остановка
```

Сервис запускается от `root` (для доступа к `/dev/ttyUSB*` и `/var/log/gpu-fan.log`),
перезапускается автоматически (`Restart=always`) и использует `SIGINT` для остановки.

## Удаление сервиса

```bash
sudo ./deploy/uninstall.sh
```

Скрипт останавливает и отключает сервис, удаляет unit-файл и выполняет `daemon-reload`.
Файлы логов `/var/log/gpu-fan.log*` **не удаляются**.

## Диагностика

| Симптом | Причина и решение |
|---------|-------------------|
| `Arduino CH340 serial port not found (expected VID:PID 1a86:7523)` | Arduino не подключена или определяется другим конвертером. Проверьте `ls /dev/ttyUSB*` и укажите `--port` явно. |
| `Multiple CH340 serial ports found` | Подключено несколько CH340-устройств — выберите нужное через `--port`. |
| `nvidia-smi failed` / `nvidia-smi not found` | Проверьте установку драйвера NVIDIA и доступность `nvidia-smi` в `PATH`. |
| Вентилятор всегда на максимуме | Arduino не получает корректные строки дольше 5 с (аварийный режим). Проверьте порт, скорость `baud`, кабель и лог. |
| Вентилятор не реагирует | Проверьте подключение пина D9, общую землю и подачу питания вентилятора. |
| Нет прав на `/dev/ttyUSB0` или `/var/log/gpu-fan.log` | Запускайте сервис от `root` или выдайте права пользователю на устройство и файл лога. |
| `avrdude: ser_open(): can't open device "/dev/ttyUSB0"` | Остановите сервис `gpu-fan`, проверьте порт и добавьте пользователя в группу `dialout`. |
| `stk500_recv(): programmer is not responding` | Для Nano выберите правильный загрузчик (`cpu=atmega328old`) или проверьте порт/кабель. |
