# 🕒 Исправление синхронизации времени в Windows (включая проблему севшей батарейки CMOS)

> 💡 **О проекте:** Это решение собрано в формате **вайб-кодинга** в ходе реальной отладки. Вся логика строится на стандартных встроенных инструментах Windows (PowerShell, реестр, `w32tm`, Планировщик заданий) — каждый может повторить и настроить всё это самостоятельно с нуля. Главная ценность этого репозитория в том, что все рабочие команды, обходы системных ограничений и костыли для севшей батарейки уже собраны в одном месте: вам не нужно тратить время на гугление и долгую пошаговую переписку с LLM.

Краткое руководство и готовый скрипт для настройки точного времени в Windows через PowerShell. Решение актуально для пользователей из России, а также для ноутбуков и ПК с севшей батарейкой материнской платы (`CMOS`), на которых при каждом включении сбрасывается дата, а стандартная служба времени блокирует синхронизацию с ошибкой:  
> *«Синхронизация не выполнена, так как запрошенное изменение времени слишком велико».*

---

## 📋 Что делает решение
1. **Снимает лимит на сдвиг времени** в реестре (`MaxPosPhaseCorrection`, `MaxNegPhaseCorrection`, `LargePhaseOffset`), разрешая системе исправлять разницу хоть в несколько лет.
2. **Добавляет надежные российские и мировые NTP-серверы** (ВНИИФТРИ, Яндекс, NTP Pool, Google, Cloudflare, Microsoft).
3. **Настраивает часовой пояс** (по умолчанию — Москва, UTC+3).
4. **Создает фоновую задачу в Планировщике Windows**, которая при каждом входе в систему ждет подключения к сети (15 секунд), подтягивает актуальную дату из HTTP-заголовка и выполняет точную синхронизацию по протоколу NTP.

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

Если вы не хотите скачивать файл, просто откройте **PowerShell от имени администратора** и по очереди вставьте два блока команд ниже.

### Шаг 1. Настройка реестра, часового пояса и NTP-серверов

```powershell
# 1. Устанавливаем часовой пояс (Москва, UTC+3). При необходимости измените на свой
Set-TimeZone -Id "Russian Standard Time"

# 2. Разрешаем любые скачки времени во всех разделах службы W32Time
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxPosPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxNegPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient" -Name "LargePhaseOffset" -Value 0xFFFFFFFF -Type DWord

# 3. Прописываем российские и мировые NTP-серверы (флаг 0x8 — режим клиента)
w32tm /config /manualpeerlist:"ntp1.vniiftri.ru,0x8 ntp2.vniiftri.ru,0x8 time.yandex.ru,0x8 0.ru.pool.ntp.org,0x8 1.ru.pool.ntp.org,0x8 https://google.com,0x8 https://cloudflare.com,0x8 https://windows.com,0x8" /syncfromflags:manual /reliable:YES /update

# 4. Включаем автозапуск службы времени и перезапускаем её
Set-Service -Name w32time -StartupType Automatic
Restart-Service w32time
```

### Шаг 2. Автоматический обход севшей батарейки CMOS при входе в систему

Если дата на устройстве отстает более чем на 15 часов, ядро Windows может всё равно заблокировать `w32tm`. Эта задача в Планировщике сначала берет актуальную дату из ответа веб-сервера, выставляет её через `Set-Date`, а затем доводит точность до миллисекунд через NTP:

```powershell
$Script = 'try { $d = (Invoke-WebRequest -Uri "http://ya.ru" -UseBasicParsing -Method Head -TimeoutSec 5).Headers.Date; if ($d) { Set-Date ([datetime]::Parse($d)) } } catch {}; w32tm /resync /force'

$Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -Command `"$Script`""
$Trigger = New-ScheduledTaskTrigger -AtLogOn
$Trigger.Delay = "PT15S"
$Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Action $Action -Trigger $Trigger -Principal $Principal -Force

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
  Unregister-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Confirm:$false
  ```

---

## 🌐 Список используемых NTP-серверов

| Сервер | Описание |
| :--- | :--- |
| `ntp1.vniiftri.ru`, `ntp2.vniiftri.ru` | Государственный эталон времени РФ (ВНИИФТРИ) |
| `time.yandex.ru` | Серверы точного времени Яндекса |
| `0.ru.pool.ntp.org`, `1.ru.pool.ntp.org` | Российский пул NTP Pool Project |
| `https://google.com` | Публичный NTP-сервер Google |
| `https://cloudflare.com` | Публичный NTP-сервер Cloudflare |
| `https://windows.com` | Стандартный сервер Microsoft |
