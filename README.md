# Kadr — монтаж коротких видео на iPhone

Этап 1: страница Cut (импорт, обрезка, перестановка, разрезание, маркеры, быстрый цвет, 9:16 и 16:9, экспорт HEVC в «Фото»). Пока только SDR Rec.709: HDR и Log получат правильную обработку на этапе 3 (CST).

## Сборка
1. Создайте пустой **публичный** репозиторий `kadr` на github.com (без README).
2. Чтобы настоящая почта не попала в публичную историю, возьмите адрес вида `...@users.noreply.github.com` в GitHub → Settings → Emails (включите Keep my email addresses private).
3. В PowerShell по очереди (замените АДРЕС и ЛОГИН):

```powershell
cd "C:\Ai papka\kadr"
```
```powershell
git config user.email "АДРЕС"
```
```powershell
git add .
```
```powershell
git commit -m "Stage 1: Cut page"
```
```powershell
git remote add origin https://github.com/ЛОГИН/kadr.git
```
```powershell
git push -u origin main
```
При первом push Git откроет браузер для входа в GitHub.

4. Вкладка Actions → build-ipa → дождитесь зелёной галочки → скачайте артефакт `Kadr-ipa` (это zip, внутри `Kadr.ipa`).
5. Если сборка красная: скопируйте блок с ошибками со страницы запуска и пришлите Claude.

## Установка
1. Установите iTunes и iCloud с сайта Apple (не из Microsoft Store), затем Sideloadly.
2. Подключите iPhone кабелем, нажмите «Доверять».
3. Перетащите `Kadr.ipa` в Sideloadly, введите свой Apple ID, нажмите Start.
4. На iPhone: Настройки → Основные → VPN и управление устройством → доверьте профиль. Затем Настройки → Конфиденциальность и безопасность → Режим разработчика → включить (потребуется перезагрузка).

Подпись живёт 7 дней: включите Auto-refresh в Sideloadly. Всегда ставьте с тем же Apple ID и не удаляйте приложение, иначе проект пропадёт.
