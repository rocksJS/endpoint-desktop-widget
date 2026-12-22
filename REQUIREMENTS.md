# Требования для корректной работы

## Готовая сборка (`EndpointDesktopWidget.exe`)

| Компонент | Требование | Зачем нужно |
|---|---|---|
| ОС | Windows 10 или 11 (x64) с активным сеансом рабочего стола | WPF-интерфейс и закрепление окна за значками рабочего стола через Win32 |
| .NET Framework | 4.x с WPF и `System.Net.WebSockets.ClientWebSocket` (встроен в Windows 10/11) | Приложение собрано под .NET Framework 4.x |
| `winsqlite3.dll` | Системная библиотека SQLite в `%SystemRoot%\System32` (входит в Windows 10/11) | Проверка статусов входа OpenCode и Chrome без Python |
| Проводник | Запущен `explorer.exe` (рабочий стол Windows) | Виджет встраивается в список значков рабочего стола |
| Права | Обычный пользователь, права администратора не нужны | Запись настроек в `%APPDATA%\OpenCodeWidget\` |

Python, PowerShell-скрипты, `pip`, Node.js и сторонние библиотеки для exe **не требуются**:
проверка входов в OpenCode и Chrome встроена в exe. Условия для самих статусов (наличие
`opencode.db`, вход в Chrome на `opencode.ai`) описаны ниже.

## Исходная PowerShell-версия (`start-widget.vbs`)

| Компонент | Требование | Зачем нужно |
|---|---|---|
| ОС | Windows 10 или 11 (x64) с активным сеансом рабочего стола | WPF-интерфейс и закрепление окна за значками рабочего стола через Win32 |
| PowerShell | Windows PowerShell 5.1 (встроен в Windows) и .NET Framework 4.x с WPF и `System.Net.WebSockets.ClientWebSocket` | Вся логика виджета и WebSocket-клиент |
| Проводник | Запущен `explorer.exe` (рабочий стол Windows) | Виджет встраивается в список значков рабочего стола |
| Права | Обычный пользователь, права администратора не нужны | Запись настроек в `%APPDATA%\OpenCodeWidget\`; для `install.bat` — доступ к папке автозагрузки `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup` |

## Для статусов входа OpenCode

Без этих компонентов виджет запускается и WebSocket-строки работают, но строки входа
остаются серыми. В PowerShell-версии для проверки также нужен Python (см. ниже); в exe
Python не нужен.

### Python 3.7+ (только для PowerShell-версии)

- Нужен настоящий Python 3.7 или новее, доступный как `py.exe` (Python Launcher) или
  `python.exe` в `PATH`.
- Используется только стандартная библиотека (`sqlite3`, `json`, `re` и т. д.), устанавливать
  пакеты через `pip` не нужно.
- Заглушка `python.exe` из Microsoft Store (App Execution Alias) не подходит: она открывает
  Store вместо запуска скрипта.
- Без Python в логе появится `python launcher not found`, и обе строки входа будут серыми.

### Строка «Вход в Opencode» (приложение)

- Установленное приложение OpenCode и выполненный в нём вход.
- Читаемая база `opencode.db` в одном из путей:
  - `%USERPROFILE%\.local\share\opencode\opencode.db`;
  - `%LOCALAPPDATA%\opencode\opencode.db`;
  - `%XDG_DATA_HOME%\opencode\opencode.db` (если переменная задана).
- В таблице `credential` должна быть активная OAuth-запись:
  `integration_id='opencode'`, `active=1`, значение — JSON с `"type": "oauth"`.
- Если приложения нет, вход не выполнен или схема базы отличается — индикатор серый.

### Строка «Вход в Opencode в браузере»

- Установленный Google Chrome с профилями в `%LOCALAPPDATA%\Google\Chrome\User Data`
  (`Default` или `Profile N`).
- Выполненный вход на `opencode.ai` в одном из этих профилей.
- Если Chrome закрыт, читается временная копия базы `Network\Cookies`.
- Если Chrome запущен и держит базу cookies заблокированной, проверяются маркеры входа в
  `Local Storage` профиля. Поэтому после выхода из аккаунта индикатор может погаснуть не
  сразу — после очистки данных сайта или перезапуска браузера без сессии.
- Другие браузеры (Edge, Firefox, Яндекс Браузер) не поддерживаются.

## Для пользовательских WebSocket-строк

- Адрес `ws://` или `wss://`, доступный с этого компьютера (сеть, прокси и брандмауэр не
  должны его блокировать).
- Сервер присылает текстовые сообщения `true` или `false` (также понимаются строки в
  кавычках и JSON-значения `true` / `false`).
- До первого сообщения и при обрыве соединения огонёк серый; переподключение выполняется
  примерно раз в 3 секунды.
- Выход в интернет нужен только для ваших WebSocket-эндпоинтов.

## Быстрая проверка

```powershell
[Environment]::OSVersion.Version                    # Windows 10/11
Test-Path "$env:SystemRoot\System32\winsqlite3.dll" # нужно для exe
$PSVersionTable.PSVersion                           # 5.1.x (для PowerShell-версии)
py -3 --version                                      # Python 3.7+ (для PowerShell-версии)
Test-Path "$env:LOCALAPPDATA\Google\Chrome\User Data"
Test-Path "$env:USERPROFILE\.local\share\opencode\opencode.db"
```

Если для PowerShell-версии `py` и `python` не найдены, а строки входа нужны — установите
Python 3 с python.org (в установщике оставьте включённым Python Launcher) и перезапустите
виджет. Для exe это не требуется.
