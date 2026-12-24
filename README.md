# 🕒 Исправление синхронизации времени в Windows (включая проблему севшей батарейки CMOS)

[![Windows](https://img.shields.io/badge/OS-Windows%2010%20%2F%2011-0078D6?logo=windows&logoColor=white)](#)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)](#)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

> 💡 **О проекте:** Это решение собрано в формате **вайб-кодинга** в ходе реальной отладки и доведено до продакшн-утилиты с проверкой серверов, логированием и откатом. Вся логика строится исключительно на стандартных встроенных инструментах Windows (PowerShell, .NET, реестр, `w32tm`, Планировщик заданий) — каждый может повторить и настроить всё это самостоятельно с нуля. Главная ценность этого репозитория в том, что все рабочие команды, обходы системных ограничений и механизмы восстановления даты для севшей батарейки уже собраны в одном месте: вам не нужно тратить время на гугление и долгую пошаговую переписку с LLM. При этом весь код ([`setup-time-sync.ps1`](setup-time-sync.ps1), [`install.cmd`](install.cmd), [`uninstall.cmd`](uninstall.cmd)) открыт — вы легко можете прогнать его через любую LLM для проверки или доработать под себя.

Готовый набор для настройки точного времени в Windows 10/11. Актуален для пользователей из России, а также для ноутбуков и ПК с севшей батарейкой материнской платы (`CMOS`), на которых при каждом включении сбрасывается дата, а штатная служба времени блокирует синхронизацию с ошибкой:  
> *«Синхронизация не выполнена, так как запрошенное изменение времени слишком велико».*

---

## 🧭 Выберите подходящий способ установки

> ⏱️ **Не спешите сразу применять первый вариант** — ниже 3 способа под разный уровень контроля и задач:

| Вариант | Кому подойдёт | Что даёт | Переход |
| :--- | :--- | :--- | :--- |
| **1. В один клик (`install.cmd`)** | Если не хочется открывать терминал | Скачать ZIP и запустить `install.cmd` с параметрами по умолчанию (МСК UTC+3) | [Перейти к варианту 1 →](#variant-1) |
| **2. Через PowerShell (`setup-time-sync.ps1`)** | Если нужно выбрать свой часовой пояс, свои NTP/HTTP-серверы, интервал или сделать полный откат `-Uninstall` | Гибкая настройка через параметры и быстрый откат | [Перейти к варианту 2 →](#variant-2) |
| **3. Вручную по шагам (без скачивания)** | Если хотите видеть каждую команду, предварительно проверить код через **LLM** или адаптировать под свои нужды | Пошаговая настройка копипастом в PowerShell | [Перейти к варианту 3 →](#variant-3) |

> ⚠️ **Примечание для корпоративных ПК:** на компьютерах в домене Active Directory время должно синхронизироваться с контроллером домена (`NT5DS`). Инструмент рассчитан на домашние и автономные ПК (Workgroup), но при откате (`uninstall.cmd` / `-Uninstall`) корректно восстановит исходные доменные настройки из резервной копии.

---

## 🏗️ Почему выбрана именно такая архитектура

Стандартные однострочные скрипты вида `w32tm /resync` не работают на компьютерах с севшей батарейкой CMOS из-за особенностей безопасности самой Windows. Чтобы обойти их, решение построено в **4 уровня**:

1. **Снятие лимитов сдвига фазы (`MaxPosPhaseCorrection`, `MaxNegPhaseCorrection`, `LargePhaseOffset`):**  
   По умолчанию Windows блокирует коррекцию времени, если разница между системными часами и сервером превышает ~15 часов (защита от подмены времени и сбоев в доменах Active Directory). Выставление значения `0xFFFFFFFF` отключает этот порог в ветках `Config` и `NtpClient`.
2. **Гибридный двухэтапный фоллбэк (Plain `HTTP HEAD` → `Set-Date` → `NTP`):**  
   При сбитом на годы системном времени ядро и `w32tm` часто всё равно отклоняют резкий скачок, а HTTPS-запросы падают из-за невалидных дат SSL-сертификатов. Поэтому перед запуском `w32tm /resync` делается лёгкий `HEAD`-запрос **без редиректов** (`AllowAutoRedirect = $false`) по обычному **`http://`** к списку резервных серверов (`ya.ru`, `vk.com`, `mail.ru`, `cp.cloudflare.com`). Из заголовка `Date` извлекается точная дата, и если расхождение превышает 30 секунд, выставляется локальное время через `Set-Date` (со сбросом кэша часовых поясов). После этого `w32tm` доводит точность до миллисекунд.
3. **Запуск через Планировщик от имени `SYSTEM`:**  
   Задача `ForceTimeSyncAtLogon` срабатывает при старте ОС (`AtStartup`), при входе пользователя (`AtLogOn`) с задержкой 15 секунд (пока поднимается Wi-Fi) и периодически в фоне (по умолчанию раз в 60 минут) — без всплывающих окон и запроса прав администратора.
4. **Проверка NTP по UDP/123 и транзакционный откат:**  
   Перед записью в реестр каждый сервер (ВНИИФТРИ, Яндекс, `ru.pool.ntp.org`, Google, Cloudflare, Microsoft) проверяется реальным 48-байтным UDP-пакетом на порт `123` — недоступные серверы автоматически исключаются. Старые настройки сохраняются в `C:\ProgramData\TimeSync\registry-backup.json`: при ошибке установки или при удалении система полностью возвращается в исходное состояние.

---

<a id="variant-1"></a>
## ⚡ Вариант 1: Установка в один клик (рекомендуется)

1. Скачайте архив репозитория (`Code → Download ZIP`) и распакуйте его в любую папку (или выполните `git clone https://github.com/SergeySoldatov/windows-cmos-time-synchronization-forced.git`).
2. Запустите **`install.cmd`** двойным кликом и подтвердите запрос прав администратора (UAC).
3. Для полного удаления задачи и отката реестра, службы и часового пояса в исходное состояние запустите **`uninstall.cmd`**.

---

<a id="variant-2"></a>
## 💻 Вариант 2: Запуск через PowerShell (гибкая настройка)

Откройте **PowerShell от имени администратора** в папке со скриптом:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
.\setup-time-sync.ps1 -Install
```

### Параметры `setup-time-sync.ps1`

| Параметр | По умолчанию | Описание |
| :--- | :--- | :--- |
| `-Install` | *(активен по умолчанию)* | Проверяет NTP, создаёт бэкап, настраивает реестр и задачу `ForceTimeSyncAtLogon`. |
| `-Uninstall` | `—` | Удаляет задачу, очищает установленные файлы и откатывает реестр, службу и таймзону из бэкапа. |
| `-SyncOnly` | `—` | Запускает только цикл синхронизации (HTTP-фоллбэк + `w32tm /resync /force`). |
| `-TimeZone` | `"Russian Standard Time"` | Часовой пояс Windows (`Get-TimeZone -ListAvailable`). Передайте `""`, чтобы не менять текущий. |
| `-NtpServers` | Пул РФ + глобальный (`0x8`) | Список NTP-серверов для проверки и настройки. |
| `-HttpFallbackUrls` | `ya.ru`, `vk.com`, `mail.ru`, `cloudflare` | Список HTTP-источников заголовка `Date` при севшей CMOS. |
| `-SyncIntervalMinutes` | `60` | Интервал фоновой синхронизации в минутах (`0` — отключить периодический триггер). |
| `-LogPath` | `C:\ProgramData\TimeSync\time-sync.log` | Путь к лог-файлу (автоматическая ротация при > 2 МБ). |

### Примеры использования

```powershell
# Установка с другим часовым поясом и интервалом опроса раз в 30 минут
.\setup-time-sync.ps1 -Install -TimeZone "Ekaterinburg Standard Time" -SyncIntervalMinutes 30

# Установка без изменения текущего часового пояса
.\setup-time-sync.ps1 -Install -TimeZone ""

# Ручной запуск синхронизации
.\setup-time-sync.ps1 -SyncOnly

# Полный откат (например, после замены батарейки CR2032)
.\setup-time-sync.ps1 -Uninstall
```

---

<a id="variant-3"></a>
## 🛠️ Вариант 3: Ручная настройка по шагам (без скачивания файлов)

Откройте **PowerShell от имени администратора** и выполните два блока команд по очереди.

### Шаг 1. Настройка реестра, часового пояса и NTP-серверов

```powershell
# 1. Устанавливаем часовой пояс (Москва, UTC+3). При необходимости измените на свой
Set-TimeZone -Id "Russian Standard Time"

# 2. Разрешаем любые скачки времени во всех разделах службы W32Time
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxPosPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxNegPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient" -Name "LargePhaseOffset" -Value 0xFFFFFFFF -Type DWord

# 3. Прописываем российские и мировые NTP-серверы (флаг 0x8 — режим клиента)
$Peers = @(
    "ntp1.vniiftri.ru,0x8",
    "ntp2.vniiftri.ru,0x8",
    "time.yandex.ru,0x8",
    "0.ru.pool.ntp.org,0x8",
    "1.ru.pool.ntp.org,0x8",
    "time.google.com,0x8",
    "time.cloudflare.com,0x8",
    "time.windows.com,0x8"
) -join " "

# 4. Включаем автозапуск службы времени, применяем пиры и перезапускаем службу
Set-Service -Name w32time -StartupType Automatic
Start-Service -Name w32time
w32tm /config /manualpeerlist:"$Peers" /syncfromflags:manual /reliable:YES /update
Restart-Service w32time
```

### Шаг 2. Автоматический обход севшей батарейки CMOS при старте и входе в систему

```powershell
$SyncScript = '$urls = ''http://ya.ru/'',''http://vk.com/'',''http://mail.ru/'',''http://cp.cloudflare.com/generate_204''; foreach ($u in $urls) { try { $req = [System.Net.HttpWebRequest]::Create($u); $req.Method = ''HEAD''; $req.AllowAutoRedirect = $false; $req.Timeout = 5000; try { $resp = $req.GetResponse() } catch [System.Net.WebException] { $resp = $_.Exception.Response }; $d = if ($resp) { $resp.Headers[''Date''] } else { $null }; if ($resp) { $resp.Close() }; if ($d) { $utc = [DateTimeOffset]::Parse($d, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime; if ([Math]::Abs(($utc - [DateTime]::UtcNow).TotalSeconds) -gt 30) { [System.TimeZoneInfo]::ClearCachedData(); Set-Date ([System.TimeZoneInfo]::ConvertTimeFromUtc($utc, [System.TimeZoneInfo]::Local)) | Out-Null }; break } } catch {} }; w32tm /resync /force'

$Action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -Command `"$SyncScript`""
$Startup   = New-ScheduledTaskTrigger -AtStartup -RandomDelay (New-TimeSpan -Seconds 15)
$Logon     = New-ScheduledTaskTrigger -AtLogOn
$Logon.Delay = "PT15S"
$Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Action $Action -Trigger @($Startup, $Logon) -Principal $Principal -Force | Out-Null

# Запускаем задачу сразу для проверки
Start-ScheduledTask -TaskName "ForceTimeSyncAtLogon"
```

---

## 🔍 Проверка и диагностика

* **Узнать текущий источник времени** (должен быть один из NTP-серверов, а не `Local CMOS Clock`):
  ```powershell
  w32tm /query /source
  ```

* **Посмотреть список всех серверов и их статус (`Active` / `Активный`):**
  ```powershell
  w32tm /query /peers
  ```

* **Проверить статус задачи и журнал работы скрипта:**
  ```powershell
  Get-ScheduledTaskInfo -TaskName "ForceTimeSyncAtLogon"
  Get-Content "C:\ProgramData\TimeSync\time-sync.log" -Tail 30
  ```

* **Принудительно запустить синхронизацию вручную:**
  ```powershell
  Start-ScheduledTask -TaskName "ForceTimeSyncAtLogon"
  ```

* **Удалить задачу (если настраивали вручную по Шагу 1–2):**
  ```powershell
  Unregister-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Confirm:$false
  ```

---

## 🌐 Список используемых NTP-серверов

| Сервер | Описание |
| :--- | :--- |
| `ntp1.vniiftri.ru`, `ntp2.vniiftri.ru` | Государственный эталон времени РФ (ВНИИФТРИ) |
| `time.yandex.ru` | Серверы точного времени Яндекса |
| `0.ru.pool.ntp.org`, `1.ru.pool.ntp.org` | Российский пул NTP Pool Project |
| `time.google.com` | Публичный NTP-сервер Google |
| `time.cloudflare.com` | Публичный NTP-сервер Cloudflare |
| `time.windows.com` | Стандартный сервер Microsoft |

---

## 📄 Лицензия

Распространяется по лицензии [MIT](LICENSE).
