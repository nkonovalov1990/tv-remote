# TV Remote

Нативный macOS-пульт (SwiftUI) для TCL / Android TV по ADB через Wi‑Fi и для термостата Tuya в домашней сети.
Спецификация: [SPEC-0001](docs/specs/0001-tv-remote/spec.md) · Решение по транспорту: [ADR-0001](docs/adr/0001-adb-transport.md) · План: [PLAN-0001](docs/plans/0001-tv-remote-plan.md) · Журнал: [milestones](docs/milestones.md)

## Запуск
```bash
brew install android-platform-tools xcodegen
xcodegen generate
xcodebuild test -project TVRemote.xcodeproj -scheme TVRemote -destination 'platform=macOS,arch=arm64'
open TVRemote.xcodeproj   # ⌘R
```

Установка в «Программы» (Launchpad, Spotlight):
```bash
xcodebuild build -project TVRemote.xcodeproj -scheme TVRemote -configuration Release -derivedDataPath build -quiet && ditto build/Build/Products/Release/TVRemote.app "/Applications/TV Remote.app"
```
На чужом Mac замените `DEVELOPMENT_TEAM` в `project.yml` на свою команду (без сертификата: `CODE_SIGN_IDENTITY: "-"` и удалите строку `DEVELOPMENT_TEAM`, но тогда разрешение ниже придётся выдавать после каждой сборки; почему — [ADR-0003](docs/adr/0003-stable-signing.md)) и снова выполните `xcodegen generate`.
При первом подключении macOS спросит доступ к локальной сети — разрешите.

На ТВ один раз: режим разработчика → «Отладка по сети»; при первом подключении отметить «Всегда разрешать» и нажать «Разрешить». Android 11+ забывает доступ, если Mac не подключался 7 дней, и спрашивает снова; отключается там же, в меню разработчика («Отключить тайм‑аут авторизации ADB», если пункт есть).

Термостат (протокол Tuya 3.3): положите `id` и локальный ключ в `~/thermostat/device.json`, `{"id": "…", "key": "…"}`, с правами `600`. IP находится сам. Этот файл не добавляйте в репозиторий. Подробнее: [SPEC-0006](docs/specs/0006-thermostat/spec.md), [ADR-0004](docs/adr/0004-tuya-local.md).

## Процесс
SDD + TDD: каждое изменение начинается с правки спецификации (R‑id), затем красный тест, код, запись в журнал вех.
