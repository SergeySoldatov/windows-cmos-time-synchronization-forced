# 🕒 Исправление синхронизации времени в Windows (включая проблему севшей батарейки CMOS)

> 💡 **О проекте:** Это решение собрано в формате **вайб-кодинга** в ходе реальной отладки. Вся логика строится на стандартных встроенных инструментах Windows (PowerShell, реестр, `w32tm`, Планировщик заданий) — каждый может повторить и настроить всё это самостоятельно с нуля. Главная ценность этого репозитория в том, что все рабочие команды, обходы системных ограничений и механизмы восстановления даты для севшей батарейки уже собраны в одном месте: вам не нужно тратить время на гугление и долгую пошаговую переписку с LLM.

Краткое руководство и готовый скрипт для настройки точного времени в Windows через PowerShell. Решение актуально для пользователей из России, а также для ноутбуков и ПК с севшей батарейкой материнской платы (`CMOS`), на которых при каждом включении сбрасывается дата, а стандартная служба времени блокирует синхронизацию с ошибкой:  
> *«Синхронизация не выполнена, так как запрошенное изменение времени слишком велико».*

---

## 🏗️ Почему выбрана именно такая архитектура

Стандартные однострочные скрипты вида `w32tm /resync` не работают на компьютерах с севшей батарейкой CMOS из-за особенностей безопасности самой Windows. Чтобы обойти их, решение построено в **4 уровня**:

1. **Снятие ограничений в реестре (`MaxPosPhaseCorrection`, `MaxNegPhaseCorrection`, `LargePhaseOffset`):**  
   По умолчанию Windows блокирует коррекцию времени, если разница между системными часами и сервером превышает ~15 часов (защита от подмены времени и сбоев в доменах Active Directory). Выставление значения `0xFFFFFFFF` отключает этот порог в ветках `Config` и `NtpClient`.
2. **Гибридный двухэтапный фоллбэк (`HTTP HEAD` → `Set-Date` → `NTP`):**  
   Даже после правки реестра в современных сборках Windows 10/11 ядро ОС часто всё равно отклоняет скачок на несколько лет через `w32tm`. Поэтому задача сначала делает легкий `HEAD`-запрос к обычному веб-серверу (`http://ya.ru`), забирает актуальную дату из HTTP-заголовка `Date` и грубо выставляет её через `Set-Date`. Использован именно протокол **`http://`**, а не `https://`, так как при сбитой системной дате проверка SSL-сертификатов всегда завершается ошибкой безопасности. Когда дата оказывается в пределах нескольких секунд от реальной, штатный `w32tm /resync` без проблем доводит точность до миллисекунд.
3. **Запуск через Планировщик с задержкой (`PT15S`) от имени `SYSTEM`:**  
   Служба времени Windows по умолчанию запускается по триггеру (раз в неделю), а не при каждом старте ПК. Задача `ForceTimeSyncAtLogon` срабатывает при каждом входе в систему от имени `SYSTEM` (не требуя прав администратора от текущего пользователя и не показывая всплывающих окон), а пауза в 15 секунд дает ноутбуку время подключиться к Wi-Fi до выполнения запроса.
4. **Мультирегиональный пул NTP-серверов с флагом `0x8` и защита от автоформатирования LLM/браузеров:**  
   Использование сразу российских эталонных серверов (ВНИИФТРИ, Яндекс, `ru.pool.ntp.org`) и мировых гигантов (Google, Cloudflare, Microsoft) гарантирует доступность точного времени при любых сетевых ограничениях. Флаг `,0x8` принудительно переводит клиент в режим обычного NTP-запроса (Client mode), чтобы сторонние серверы не игнорировали пакеты от Windows.  
   *Примечание по стилю кода:* со стороны конструкция `@("time", "google", "com") -join "."` выглядит как классический «индусский код», но это осознанный защитный приём. При копировании кода из веб-интерфейсов LLM или браузеров автопарсеры ссылок подменяют известные домены на кликабельные `https://...`, что ломает `w32tm`. Использовать похожие Unicode-символы (например, `․` U+2024) вместо точек нельзя — DNS-резолвер Windows не примет не-ASCII символы и выдаст ошибку. Динамическая склейка массива гарантирует валидные ASCII-точки при запуске и защищает скрипт при копировании.

---

## ⚡ Вариант 1: Запуск готовым скриптом (быстрый)

1. Скачайте файл `setup-time-sync.ps1` из этого репозитория.
2. Откройте **PowerShell от имени администратора** и перейдите в папку со скачанным файлом (например, `cd ~\Downloads`).
3. Разрешите выполнение скриптов для текущей сессии и запустите файл:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\setup-time-sync.ps1
```

---

## 🛠️ Вариант 2: Ручная настройка по шагам

Если вы не хотите скачивать файл, откройте **PowerShell от имени администратора** и по очереди выполните два блока команд ниже.

### Шаг 1. Настройка реестра, часового пояса и NTP-серверов

```powershell
# 1. Устанавливаем часовой пояс (Москва, UTC+3). При необходимости измените на свой
Set-TimeZone -Id "Russian Standard Time"

# 2. Разрешаем любые скачки времени во всех разделах службы W32Time
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxPosPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxNegPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient" -Name "LargePhaseOffset" -Value 0xFFFFFFFF -Type DWord

# 3. Прописываем российские и мировые NTP-серверы (флаг 0x8 — режим клиента)
\$Peers = @(
    "ntp1.vniiftri.ru,0x8",
    "ntp2.vniiftri.ru,0x8",
    "time.yandex.ru,0x8",
    "0.ru.pool.ntp.org,0x8",
    "1.ru.pool.ntp.org,0x8",
    (@("time", "google", "com") -join ".") + ",0x8",
    (@("time", "cloudflare", "com") -join ".") + ",0x8",
    (@("time", "windows", "com") -join ".") + ",0x8"
) -join " "
w32tm /config /manualpeerlist:"\$Peers" /syncfromflags:manual /reliable:YES /update

# 4. Включаем автозапуск службы времени и перезапускаем её
Set-Service -Name w32time -StartupType Automatic
Restart-Service w32time
```

### Шаг 2. Автоматический обход севшей батарейки CMOS при входе в систему

```powershell
Script = 'try d = (Invoke-WebRequest -Uri "http://ya.ru" -UseBasicParsing -Method Head -TimeoutSec 5).Headers.Date; if (\(d) { Set-Date ([datetime]::Parse(\)d)) } } catch {}; w32tm /resync /force'

\$Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -Command `"$Script`""
\(Trigger = New-ScheduledTaskTrigger -AtLogOn\)Trigger.Delay = "PT15S"
\$Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Action \$Action -Trigger Trigger -Principal Principal -Force

# Запускаем задачу сразу для проверки
Start-ScheduledTask -TaskName "ForceTimeSyncAtLogon"
```

---

## 🔍 Полезные команды для проверки и управления

* **Узнать текущий источник синхронизации** (должен отобразиться один из серверов, а не `Local CMOS Clock`):
  ```powershell
  w32tm /query /source
  ```

* **Посмотреть список всех серверов и их статус (`Активный` / `Active`):**
  ```powershell
  w32tm /query /peers
  ```

* **Проверить статус задачи в Планировщике:**
  ```powershell
  Get-ScheduledTaskInfo -TaskName "ForceTimeSyncAtLogon"
  ```

* **Принудительно синхронизировать время вручную:**
  ```powershell
  Start-ScheduledTask -TaskName "ForceTimeSyncAtLogon"
  ```

* **Удалить задачу (когда замените батарейку CR2032 на материнской плате):**
  ```powershell
  Unregister-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Confirm:\$false
  ```

---

## 🌐 Список используемых NTP-серверов

| Сервер | Описание |
| :--- | :--- |
| `ntp1.vniiftri.ru`, `ntp2.vniiftri.ru` | Государственный эталон времени РФ (ВНИИФТРИ) |
| `time.yandex.ru` | Серверы точного времени Яндекса |
| `0.ru.pool.ntp.org`, `1.ru.pool.ntp.org` | Российский пул NTP Pool Project |
| `time` + `.google.com` | Публичный NTP-сервер Google |
| `time` + `.cloudflare.com` | Публичный NTP-сервер Cloudflare |
| `time` + `.windows.com` | Стандартный сервер Microsoft |
