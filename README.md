# GPU Fan — управление вентилятором по температуре NVIDIA GPU

Проект автоматически управляет 4-проводным PWM-вентилятором охлаждения видеокарты NVIDIA:
Python-скрипт на Linux-хосте снимает температуры GPU через `nvidia-smi` и отправляет их
по USB-Serial на Arduino с конвертером CH340. Прошивка Arduino выбирает максимальную
температуру из поступивших значений и регулирует ШИМ вентилятора по линейной кривой.

## Состав проекта

| Файл | Назначение |
|------|------------|
| [`send_temperature.py`](send_temperature.py:1) | Хостовая утилита: опрос `nvidia-smi`, автоопределение порта CH340 и отправка температур строками CSV |
| [`fan_pwm_control/fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:1) | Прошивка Arduino: парсинг температур, расчёт ШИМ 25 кГц, аварийный режим |
| [`deploy/gpu-fan.service.in`](deploy/gpu-fan.service.in:1) | Шаблон systemd-юнита для запуска утилиты как сервиса |
| [`deploy/install.sh`](deploy/install.sh:1) | Установка и запуск systemd-сервиса (от `root`) |
| [`deploy/uninstall.sh`](deploy/uninstall.sh:1) | Удаление systemd-сервиса (логи сохраняются) |

## Как это работает

1. [`send_temperature.py`](send_temperature.py:1) периодически (по умолчанию раз в 1 с)
   вызывает `nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits`
   и получает список температур всех GPU, например `45\n52`.
2. Значения объединяются в строку без пробелов (`45,52`) и отправляются в Serial-порт
   Arduino с завершающим `\n` (скорость 9600 бод).
3. Скетч [`fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:1) накапливает
   входящие символы до `\r`/`\n`, разбирает CSV-строку, проверяет каждое значение
   и берёт **максимальную** температуру (самый горячий GPU).
4. Максимальная температура преобразуется в процент мощности вентилятора
   ([`fanPercentForTemperature()`](fan_pwm_control/fan_pwm_control.ino:49)):

   | Температура | Мощность вентилятора |
   |-------------|----------------------|
   | ≤ 30 °C | 20 % |
   | от 30 °C до 60 °C | линейно от 20 % до 70 % |
   | ≥ 60 °C | 70 % |

5. ШИМ-сигнал 25 кГц формируется таймером Timer1 на пине **D9** через библиотеку
   `TimerOne` ([`setup()`](fan_pwm_control/fan_pwm_control.ino:144)).
6. Если сообщения не поступают более **5 секунд** ([`MESSAGE_TIMEOUT_MS`](fan_pwm_control/fan_pwm_control.ino:23)),
   включается аварийный режим — вентилятор переводится на максимум (70 %) до получения
   следующей корректной строки. Битые строки игнорируются и не сбрасывают таймаут.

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
- библиотека **TimerOne** (менеджер библиотек Arduino IDE);
- USB-Serial конвертер CH340.

## Схема подключения

- Пин **D9** Arduino → вход управления PWM вентилятора (обычно синий провод).
  При необходимости используйте open-collector/open-drain драйвер, как требует вентилятор.
- Arduino и питание вентилятора должны иметь **общую землю (GND)**.
- Питание вентилятора (обычно 12 В) подаётся от отдельного источника, не от Arduino.
- Arduino подключается к хосту по USB (CH340).

Комментарий со схемой также находится в начале скетча:
[`fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:6).

## Прошивка Arduino

1. Установите в Arduino IDE библиотеку `TimerOne` (Sketch → Include Library → Manage Libraries).
2. Откройте [`fan_pwm_control/fan_pwm_control.ino`](fan_pwm_control/fan_pwm_control.ino:1).
3. Выберите плату (Arduino Uno/Nano) и порт CH340.
4. Прошейте плату.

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
