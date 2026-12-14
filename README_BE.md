<p align="right"><b>macOS</b> · <a href="https://github.com/tw93/Mole/tree/windows#readme">Windows</a> · <a href="https://github.com/tw93/Mole/tree/linux#readme">Linux</a></p>

<div align="center">
  <h1>Mole</h1>
  <p><b>Глыбокая ачыстка, выдаленне праграм, аптымізацыя, аналіз дыска і маніторынг вашага Mac. Бясплатны CLI з адкрытым зыходным кодам, а таксама праграма для Mac.</b></p>
  <p><a href="README.md">English</a> · <a href="README_CN.md">中文</a> · <a href="README_TW.md">繁體</a> · <a href="README_JA.md">日本語</a> · <a href="README_KR.md">한국어</a> · <a href="README_DE.md">Deutsch</a> · <a href="README_FR.md">Français</a> · <a href="README_PL.md">Polski</a> · <a href="README_PT-BR.md">Português</a> · <a href="README_UA.md">Українська</a> · <a href="README_RU.md">Русский</a> · Беларуская</p>
  <a href="https://github.com/tw93/mole/stargazers"><img src="https://img.shields.io/github/stars/tw93/mole?style=flat-square" alt="Stars"></a>
  <a href="https://github.com/tw93/mole/releases"><img src="https://img.shields.io/github/v/release/tw93/mole?label=version&style=flat-square" alt="Version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL_v3-blue.svg?style=flat-square" alt="License"></a>
  <a href="https://github.com/tw93/mole/commits"><img src="https://img.shields.io/github/commit-activity/m/tw93/mole?style=flat-square" alt="Commits"></a>
  <a href="https://x.com/HiTw93"><img src="https://img.shields.io/badge/follow-Tw93-red?style=flat-square&logo=x" alt="Twitter"></a>
  <a href="https://t.me/+9f9gf4ZrFSQ2OWVl"><img src="https://img.shields.io/badge/chat-Telegram-blueviolet?style=flat-square&logo=Telegram" alt="Telegram"></a>
</div>

<p align="center">
  <img src="./docs/img/big-mole.png" alt="Вынікі ачысткі Mole" width="1000" />
</p>

> 💡 Гэты рэпазітарый змяшчае бясплатны CLI з адкрытым зыходным кодам (`mo`), і `brew install mole` усталёўвае толькі CLI. Натыўная [праграма Mole для Mac і Windows](https://mole.fit/) мае больш функцый, ёю прасцей карыстацца, і яна спампоўваецца асобна.

## Магчымасці

- **Усё ў адным CLI**: спалучае сцэнарыі працы ў стылі CleanMyMac, AppCleaner, DaisyDisk і iStat Menus у адной камандзе тэрмінала
- **Глыбокая ачыстка**: выдаляе кэшы, журналы, рэшткі і асірацелыя даныя праграм, каб вызваліць месца на дыску
- **Разумнае выдаленне праграм**: выдаляе праграмы разам з LaunchAgents, наладамі і рэшткамі
- **Аналізатар дыска**: паказвае занятасць дыска ў інтэрактыўным TUI, знаходзіць вялікія файлы і дазваляе хадзіць па папках
- **Абслугоўванне сістэмы**: ачышчае кэш DNS, абнаўляе QuickLook і значкі, аптымізуе сістэмныя базы даных
- **Маніторынг у рэальным часе**: паказвае загрузку CPU, памяць, дыскавы ўвод-вывад, сеткавы трафік і статыстыку працэсаў

## Хуткі старт

Mole патрабуе macOS 12 або навейшай і падтрымлівае Mac як з Intel, так і з Apple Silicon. Калі Homebrew больш не падтрымлівае вашу версію macOS, усталюйце Mole скрыптам.

**Усталёўка праз Homebrew**

```bash
brew install mole
```

**Або скрыптам**

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash
```

**З ШІ-агентам**

Скажыце свайму агенту:

> Install Mole for me by reading https://raw.githubusercontent.com/tw93/Mole/main/llms.txt

Або ўсталюйце навык (skill) самі. З ім Claude Code, Codex, Cursor і іншыя агенты паказваюць кожную ачыстку з `--dry-run`, перш чым нешта выдаліць, а выдаленне праграм і крокі з правамі адміністратара пакідаюць вам. Абнаўленне: `npx skills update -g -y`.

```bash
npx skills add tw93/Mole -a claude-code codex cursor -g -y
```

Як плагін хоста: у Claude Code `/plugin marketplace add tw93/Mole`, потым `/plugin install mole@mole`; у Codex `codex plugin marketplace add tw93/Mole`, потым `codex plugin add mole@mole`; у DeepSeek Harness `dsh plugin --profile <name> add dsh-mole`.

**Запуск**

```bash
mo                           # Інтэрактыўнае меню
mo clean                     # Глыбокая ачыстка + рэшткі ўжо выдаленых праграм
mo uninstall                 # Выдаліць усталяваныя праграмы разам з рэшткамі
mo optimize                  # Абнавіць кэшы і службы
mo analyze                   # Візуальны агляд дыска (або 'mo analyse')
mo status                    # Панэль стану сістэмы ў рэальным часе
mo purge                     # Ачысціць артэфакты зборкі праектаў
mo installer                 # Знайсці і выдаліць файлы ўсталёўшчыкаў
mo slim                      # Выдаліць код для Intel з універсальных праграм

mo touchid                   # Наладзіць Touch ID для sudo
mo completion                # Наладзіць аўтадапаўненне ў абалонцы
mo update                    # Абнавіць Mole
mo update --nightly          # Абнавіць да апошняй яшчэ не выпушчанай зборкі з main, толькі для ўсталёўкі скрыптам
mo remove                    # Выдаліць Mole з сістэмы
mo --help                    # Паказаць даведку
mo --version                 # Паказаць усталяваную версію
```

**Бяспечны папярэдні прагляд**

```bash
mo clean --dry-run
mo uninstall --dry-run
mo optimize --dry-run
mo purge --dry-run
mo installer --dry-run
mo slim --dry-run
mo history
mo history --json

mo clean --dry-run --debug   # Папярэдні прагляд + падрабязныя журналы
mo optimize --whitelist      # Кіраваць абароненымі правіламі аптымізацыі
mo clean --whitelist         # Кіраваць абароненымі кэшамі
mo purge --paths             # Наладзіць папкі для пошуку праектаў
mo analyze /Volumes          # Аналізаваць толькі знешнія дыскі
mo analyze /private/tmp      # Праглядзець часовыя папкі карыстальніка
```

<details>
<summary><strong>Іншыя спосабы ўсталёўкі</strong></summary>

Каб усталяваць пэўны выпуск, перадайце любы тэг са [старонкі выпускаў](https://github.com/tw93/mole/releases), з пачатковай `V` або без яе. Каб замест гэтага сачыць за галінай распрацоўкі, перадайце `main`:

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash -s -- 1.75.0
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash -s -- main
```

`main` усталёўвае яшчэ не выпушчаны код з асноўнай галіны, таму магчымыя недапрацоўкі. `latest` па-ранейшаму працуе як састарэлы псеўданім для `main`; нягледзячы на назву, ён не ўсталёўвае найноўшы стабільны выпуск.

Звычайна скрыпт усталёўвае Mole у `/usr/local/bin`, і для гэтага можа спатрэбіцца пароль адміністратара. Усталюйце Mole ў папку, якая належыць вашаму карыстальніку, калі хочаце, каб далейшыя запускі `mo update` не патрабавалі пароля:

```bash
mkdir -p "$HOME/.local/bin"
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash -s -- --prefix "$HOME/.local/bin"
export PATH="$HOME/.local/bin:$PATH"
```

Дадайце той жа экспарт `PATH` у `~/.zshrc` або ў профіль сваёй абалонкі, каб ён дзейнічаў у новых тэрміналах. Mole абнаўляе тую ўсталёўку, з якой яго запусцілі, таму і далей карыстаецца гэтай папкай. Камандам, якія змяняюць сістэмныя файлы, усё яшчэ можа спатрэбіцца доступ адміністратара.

**Nix**

На macOS карыстальнікі Nix могуць усталяваць flake з `main`, у якім ёсць яшчэ не выпушчаныя змены:

```bash
nix profile install github:tw93/mole/main#mole
nix profile upgrade mole
nix profile remove mole
```

Для дэкларатыўнай усталёўкі дадайце `github:tw93/mole/main` як уваход (input) flake і выкарыстоўвайце яго пакет `packages.${system}.mole`. Абнаўляйце і выдаляйце Mole праз Nix; `mo update` і `mo remove` не змяняюць усталёўкі, якімі кіруе Nix.

</details>

**У Windows** ([Windows CLI](https://github.com/tw93/Mole/tree/windows#readme))

```powershell
iwr -useb https://raw.githubusercontent.com/tw93/Mole/windows/quick-install.ps1 | iex
```

**У Linux** ([Linux CLI](https://github.com/tw93/Mole/tree/linux#readme))

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/Mole/linux/install.sh | bash
```

Mole распаўсюджваецца толькі праз Homebrew, гэты рэпазітарый і [mole.fit](https://mole.fit/). `molemac.com`, `moleapp.net`, `molefit.com` і `macmole.fit` не маюць дачынення да Mole, а праграма для Windows на `mole.bluecatbot.com` з'яўляецца асобным праектам супольнасці.

## Бяспека

Mole можа выдаляць файлы, таму ён правярае шляхі, абараняе агульныя і сістэмныя месцы і просіць пацвярджэння, калі дзеянне гэтага патрабуе. Калі Mole не можа даказаць, што змяняць элемент бяспечна, ён прапускае яго або адмаўляецца з ім працаваць.

- `clean`, `uninstall`, `purge`, `installer`, `slim` і `remove` могуць выдаляць файлы, таму спачатку правярайце іх з `--dry-run`, а пры патрэбе дадавайце `--debug`
- Запускайце Mole без `sudo`; ён запытвае доступ адміністратара толькі тады, калі гэта неабходна
- Пасля пацвярджэння `mo uninstall`, `mo analyze` і `mo slim` па змаўчанні перамяшчаюць выдаленае ў Сметніцу; `clean`, `purge` і `installer` выдаляюць назаўсёды. `mo uninstall --permanent` абыходзіць Сметніцу
- Дзеянні ачысткі запісваюцца ў `~/Library/Logs/mole/operations.log`; праглядайце іх праз `mo history` або адключыце запіс з дапамогай `MO_NO_OPLOG=1`
- Абараняйце кэшы праз `mo clean --whitelist`, а элементы абслугоўвання праз `mo optimize --whitelist`
- Калі файл белага спісу немагчыма прачытаць, `clean`, `purge` і `optimize` спыняюцца, а не працуюць без яго

Глядзіце [SECURITY.md](SECURITY.md) і [SECURITY_AUDIT.md](SECURITY_AUDIT.md): там апісана, як паведамляць пра праблемы, а таксама межы бяспекі і цяперашнія абмежаванні.

## Налады

Mole працуе без налад. Гэтыя зменныя асяроддзя прыстасоўваюць яго да павольных дыскаў, сеткі, якая завісла, або воблачных мантаваных сховішчаў; павялічвайце тайм-аўт толькі тады, калі Mole паведамляе, што крок перавысіў час чакання.

- `MOLE_TIMEOUT_QUICK_DETECT_SEC` (2): праверкі даступнасці каманд
- `MOLE_TIMEOUT_SHORT_QUERY_SEC` (3): лёгкія запыты, такія як `df` і `tmutil status`
- `MOLE_TIMEOUT_MEDIUM_PROBE_SEC` (5): праверкі, якія абыходзяць дрэва папак або звяртаюцца да сеткі
- `MOLE_TIMEOUT_PKG_LIST_SEC` (10): спісы ад менеджараў пакетаў, такія як `brew list`
- `MOLE_TIMEOUT_PKG_CLEANUP_SEC` (20): ачыстка кэшаў, якая абыходзіць дыск
- `MOLE_TIMEOUT_DISK_VERIFY_SEC` (30): праверка і выпраўленне файлавай сістэмы
- `MOLE_TIMEOUT_HINT_SCAN_SEC` (15): неабмежаванае сканаванне папак карыстальніка
- `MOLE_CLOUD_OFFICE_SECTION_BUDGET_SEC` (300): агульны ліміт часу для раздзела ачысткі воблачных сховішчаў і Office

Лік у дужках азначае значэнне па змаўчанні ў секундах. Напрыклад, дайце сканаванню больш часу на павольным дыску:

```bash
MOLE_TIMEOUT_HINT_SCAN_SEC=60 MOLE_TIMEOUT_MEDIUM_PROBE_SEC=15 mo clean
```

## Падрабязна пра магчымасці

Прыклады ніжэй скарочаныя. Даступныя элементы, памеры і прычыны пропуску залежаць ад вашага Mac.

### Ачыстка (Clean)

`mo clean` праглядае кэшы, журналы, часовыя файлы, артэфакты распрацоўкі, пра якія вядома, што іх бяспечна выдаляць, і рэшткі праграм, якія ўжо не ўсталяваныя. Па змаўчанні ён ачышчае `~/.Trash`; каб захаваць яго змесціва, выберыце радок Trash у `mo clean --whitelist`, у тым жа меню, дзе абараняюцца кэшы, якія вы хочаце захаваць. Сметніцы на тамах, такія як `/Volumes/*/.Trashes`, пры гэтым не ачышчаюцца. Выбар захоўваецца ў `~/.config/mole/whitelist`. Перш чым дадаваць уласныя шляхі, адкрыйце меню і націсніце Enter, каб захаваць выбар, а потым дапішыце па адным шляху ў радок. Калі файл ужо існуе, ён замяняе неабавязковыя значэнні па змаўчанні; убудаваная ахова ўсё роўна дзейнічае.

```text
$ mo clean

Clean Your Mac

⚙ Apple Silicon | Free space: 219.0GB

➤ User essentials
  ✓ User app cache · 18 items, 2.4GB
  ✓ User app logs · 7 items, 12.8MB
  ✓ Trash · emptied, 9 items

➤ App caches
  ✓ App Store cache · 8 items, 248.5MB

➤ Browsers
  ✓ Safari cache · 24 items, 642.1MB
  ✓ Chrome cache · 31 items, 1.2GB

➤ Developer tools
  ✓ npm cache · cleaned
  ◎ pnpm cache · skipped (pnpm busy)

======================================================================
Cleanup complete
Removed: 4.5GB · 97 items
Free space: 223.5GB (+4.5GB)
======================================================================
```

### Выдаленне праграм (Uninstall)

`mo uninstall` выдаляе ўсталяваную праграму разам са звязанымі файламі, якія Mole можа надзейна аднесці да гэтай праграмы. Агульныя даныя захоўваюцца, калі іх яшчэ выкарыстоўвае іншая ўсталяваная копія. Калі праграма ўжо выдаленая, скарыстайцеся `mo clean`, каб знайсці рэшткі.

Даныя, што захоўваюцца пад уласным ідэнтыфікатарам праграмы, напрыклад яе кантэйнер, налады і вэб-сховішча, выдаляюцца разам з праграмай; іншыя асабістыя даныя, знойдзеныя па назве, па змаўчанні захоўваюцца, а `mo uninstall --keep-data` захоўвае іх усе. Націсніце `D` у папярэднім праглядзе выдалення, каб выбраць асобныя шляхі да даных. `mo uninstall --with-data` адразу вылучае гэтыя даныя, акрамя профіляў браўзераў і кантэйнераў App Group; папярэдні прагляд паказвае іх асобна, і `D` па-ранейшаму дазваляе захаваць любы шлях. Пасля выдалення спасылкі ў наладах абалонкі, Hook або MCP толькі пералічваюцца з назвай файла і нумарам радка; Mole не змяняе гэтыя канфігурацыі.

```text
$ mo uninstall

Select Apps to Remove  1/3 selected

➤ ● Photoshop 2024                4.20GB | 2mo ago
  ○ IntelliJ IDEA                 2.80GB | 3d ago
  ○ Premiere Pro                  3.40GB | 2w ago

Files to be removed:

✓ Photoshop 2024, 4.20GB
  ✓ /Applications/Adobe Photoshop 2024/Adobe Photoshop 2024.app

Personal data to remove:
  ✓ ~/Library/Preferences/com.adobe.Photoshop.plist

Personal data kept:
  ~/Library/Application Support/Adobe/Adobe Photoshop 2024

D choose personal data

======================================================================
Uninstall complete
Removed 1 app · 4.20GB: Photoshop 2024
======================================================================
```

### Аптымізацыя (Optimize)

`mo optimize` выконвае абмежаванае абслугоўванне падтрымліваемых службаў Finder, сеткі, баз даных і macOS. Задачы, якія не патрэбныя, у дадзены момант небяспечныя або недаступныя, прапускаюцца з указаннем прычыны. Каб выключыць задачы або шаблоны шляхоў, выкарыстоўвайце `mo optimize --whitelist`: напрыклад, доўга падлучаны вобраз дыска ў `/Volumes/mail`, які не павінен трапляць у кандыдаты на адлучэнне.

```text
$ mo optimize

Optimize

⚙ System  18/32 GB RAM | 616/926 GB Disk | Uptime 6d

PERFORMANCE DIAGNOSIS
  ✓ No sustained high-CPU bottleneck detected

➤ Finder Cache Refresh
  ✓ QuickLook thumbnails refreshed
  ✓ Icon services cache rebuilt

➤ Network Cache Refresh
  ✓ DNS cache refreshed

➤ Database Optimization
  ◎ Close these apps before database optimization: Safari

➤ Disk Health
  ✓ Disk verify skipped

======================================================================
Optimization Complete
Applied 2 optimizations
13 unchanged | 3 skipped | 1 unavailable
======================================================================
```

### Аналіз дыска (Analyze)

`mo analyze` адкрывае агляд дыска ў тэрмінале. Ён падтрымлівае навігацыю стрэлкамі і клавішамі Vim, фільтрацыю, множны выбар, папярэдні прагляд у Finder і перамяшчэнне ў Сметніцу пасля пацвярджэння. Знешнія дыскі ў агульны агляд па змаўчанні не ўключаюцца; праглядайце іх з дапамогай `mo analyze /Volumes` або канкрэтнага шляху мантавання. Выкарыстоўвайце `mo analyze /private/tmp`, каб праглядаць часовыя файлы свайго карыстальніка і не рабіць іх мэтамі аўтаматычнай ачысткі. Пры пафайлавым сканаванні клоны APFS, у якіх усе блокі агульныя, улічваюцца адзін раз; хуткія ацэнкі памеру папак усё яшчэ могуць улічваць агульныя блокі больш за адзін раз.

Памер, які заканчваецца на `+`, утрымлівае байты, вымераныя пры частковым сканаванні; `unknown` азначае, што памер не ўдалося вымераць. Вынікі, перапыненыя часовымі збоямі, такімі як тайм-аўты, не замяняюць поўныя вымярэнні з кэша, і наступнае абнаўленне можа аднавіць адсутныя даныя. Папкі, якія macOS не дазваляе тэрміналу чытаць, застаюцца вымеранымі часткова, пакуль доступ не зменіцца. Спіс у тэрмінале паказвае 30 найбуйнейшых элементаў, таму элемент, які немагчыма прачытаць, можа не трапіць у гэты спіс; агульная сума ўсё роўна паказвае, што сканаванне частковае. Вывад JSON для папкі ўключае ўсе прасканаваныя элементы.

`mo analyze --json /path` дадае `scan_status` да выніку і да кожнага элемента: `complete`, `partial` або `unavailable`. Лікавыя памеры ўтрымліваюць вымераныя байты; нуль са статусам `unavailable` не азначае пустую папку. Частковае сканаванне ўсё роўна завяршаецца паспяхова, таму аўтаматызацыя павінна правяраць `scan_status`. Паўната дзейнічае ў межах існуючых выключэнняў сканавання Mole і не гарантуе атамарнага здымка файлавай сістэмы.

```text
$ mo analyze

Analyze Disk  (302.1GB free)
Select a location to explore:

 ▶  1. ████████████████████████  47.9%  |  Home                       75.4GB
    2. ███████████               22.0%  |  User Library               34.6GB
    3. ███████                   14.2%  |  Applications               22.4GB
    4. █████                     10.7%  |  System Library             16.9GB
    5. ███                        5.2%  |  Old Downloads (90d+)       8.2GB  >3mo
```

### Стан сістэмы (Status)

`mo status` паказвае панэль толькі для чытання: абсталяванне, нагрузка на сістэму, актыўнасць дыска, сеткавы трафік, сілкаванне і працэсы.

Калі маршрут IPv4 па змаўчанні ідзе праз тунэль, графікі сеткі выкарыстоўваюць хуткасці гэтага інтэрфейсу, каб не лічыць той самы трафік яшчэ раз на яго фізічным носьбіце. JSON захоўвае хуткасці па кожным інтэрфейсе, у тым ліку па маршрутызаваным тунэлі; бяздзейныя тунэлі, праз якія не ідзе маршрут па змаўчанні, застаюцца схаванымі.

```text
$ mo status

Mole Status  Health ● 92  MacBook Pro · M4 Pro · 32GB · macOS 26

⚙ CPU                                    ▦ Memory
Total   ████████████░░░░░░░  45.2%       Used    ███████████░░░░░░░  58.4%
Load    0.82 / 1.05 / 1.23 (8 cores)     Total   18.7 / 32.0 GB
Core 1  ███████████████░░░░  78.3%       Free    ████████░░░░░░░░░░  41.6%
Core 2  ████████████░░░░░░░  62.1%       Avail   13.3 GB

▤ Disk                                   ⚡ Power
INTR    ██████░░░  620G used, 306G free  Level   ██████████████████  100%
Total   926G · APFS · 96G purgeable      Health  █████████████████░   96%
I/O     ▮▯▯▯▯ R 2.1 · ▮▮▮▯▯ W 18.3 MB/s  AC 96W · Healthy · 423 cycles · 31°C

⇅ Network                                ▶ Processes
Down    ▁▁█▂▁▁▁▁▁▁▁▁▇▆▅▂  0.54 MB/s      Zombies 3 · Chrome (4242) ×3
Up      ▄▄▄▃▃▃▄▆▆▇█▁▁▁▁▁  0.02 MB/s      Code       ▮▮▮▮▯  42.1%
Proxy   HTTP · 192.168.1.100             Chrome     ▮▮▮▯▯  28.3%
```

Ацэнка стану спалучае CPU, памяць, запоўненасць дыска, стан SMART, увод-вывад, тэмпературу, стан акумулятара і час працы, з каляровымі дыяпазонамі. Націсніце `k`, каб паказаць або схаваць ката, `c`, каб пераключаць колькасць паказаных ядраў CPU, або `q`, каб выйсці; налады адлюстравання захоўваюцца.

<details>
<summary><strong>JSON, NDJSON і папярэджанні пра працэсы</strong></summary>

- `mo analyze --json ~/Documents` вяртае аднаразовую справаздачу пра дыск у фармаце JSON
- `mo status --json` вяртае аднаразовы здымак стану ў фармаце JSON
- `mo status | jq '.health_score'` аўтаматычна пераходзіць на JSON, калі вывад перадаецца па канвееры (pipe)
- `mo status --watch --interval 2s` перадае струмень JSON, падзелены на радкі, ад ужо запушчанага зборшчыка даных
- `mo history --json` вяртае дзеянні ачысткі ў фармаце JSON. Сеансы ўключаюць `run_id` (непразрысты радок, пусты, калі ідэнтыфікатар не быў запісаны) і `attribution`: `run` для ідэнтыфікаваных запускаў, `command` для састарэлага групавання па камандах або `ambiguous`, калі старыя меткі не дазваляюць адрозніць перапыненне ад запускаў, што перакрываюцца. Запісаныя дзеянні застаюцца даступнымі; неадназначныя лічбы нельга надзейна аднесці да асобных запускаў. Пусты `ended_at` азначае, што метка завяршэння не была запісана
- `mo uninstall --list` вяртае ўсталяваныя праграмы ў фармаце JSON з палямі `name`, `bundle_id`, `source`, `uninstall_name`, `path` і `size`

```text
$ mo analyze --json ~/Documents
{
  "path": "/Users/you/Documents",
  "overview": false,
  "entries": [
    { "name": "Library", "path": "...", "size": 80939438080, "is_dir": true }
  ],
  "large_files": [
    { "name": "backup.zip", "path": "...", "size": 8796093022 }
  ],
  "total_size": 168393441280,
  "total_files": 42187
}

$ mo status --json
{
  "host": "MacBook-Pro",
  "health_score": 92,
  "cpu": { "usage": 45.2, "logical_cpu": 8 },
  "memory": { "total": 34359738368, "used": 20078972109, "used_percent": 58.4 },
  "disks": [],
  "process_collected_at": "2026-08-29T12:30:00Z",
  "process_stale": false,
  "zombie_count": 3,
  "zombie_parents": [
    { "pid": 4242, "name": "Google Chrome for Testing", "count": 3 }
  ],
  "zombie_parents_complete": true,
  "uptime": "3d 12h 45m"
}
```

Дыягностыка зомбі-працэсаў працуе толькі на чытанне, не ўплывае на ацэнку стану і не завяршае працэсы. Пакуль у Mole няма ўдалага здымка працэсаў,
`process_collected_at`, `process_stale`, `zombie_count` і `zombie_parents_complete` адсутнічаюць, а `zombie_parents` мае значэнне `null`.
Наступныя хуткія здымкі і здымкі ў рэжыме watch паўторна выкарыстоўваюць апошні ўдалы здымак з яго першапачатковым `process_collected_at`
і задаюць `process_stale: true`; жывы здымак працэсаў задае `false`. Лічба `0` азначае, што Mole правёў вымярэнне і не знайшоў
зомбі-працэсаў. Зводкі па бацькоўскіх працэсах змяшчаюць не больш за трох вядомых уладальнікаў;
`zombie_parents_complete: false` азначае, што прыналежнасць была недаступная, няпоўная або абрэзаная.

Калі адзін зборшчык даных не спрацаваў, `mo status --json` усё роўна выводзіць сабраныя метрыкі, паведамляе пра збой
у stderr і завяршаецца паспяхова, гэтак жа як `--watch` працягвае перадаваць струмень. Ён завяршаецца з кодам 1,
калі недаступная ніводная з метрык CPU, памяці, дыска або працэсаў, або калі не ўдаецца вывесці JSON.

Status таксама падтрымлівае папярэджанні толькі для чытання пра працэсы, якія доўга перавышаюць парог загрузкі CPU. Каб наладзіць або адключыць іх, выкарыстоўвайце `--proc-cpu-threshold`, `--proc-cpu-window` або `--proc-cpu-alerts=false`.

</details>

### Ачыстка праектаў (Purge)

`mo purge` знаходзіць артэфакты праектаў, якія можна сабраць нанова, напрыклад `node_modules`, `target`, `.build`, `build` і `dist`. Ён групуе артэфакты па праектах і назаўсёды выдаляе толькі тыя элементы, якія вы пацвердзілі. Артэфакты, файлы ў якіх змяняліся за апошнія 7 дзён, або актыўнасць якіх Mole не можа праверыць, па змаўчанні не вылучаюцца. Mole выкарыстоўвае `fd`, калі ён ёсць, інакш `find`, і абараняе папкі з файламі ключавых пар для разгортвання, укладзенымі рэпазітарыямі Git або файламі, якія адсочвае Git. Неінтэрактыўныя запускі патрабуюць `mo purge --yes`; спачатку праглядзіце кандыдатаў з дапамогай `mo purge --dry-run`.

Выкарыстоўвайце Page Up/Down або `h`/`l`, каб перагарнуць старонку, `[`/`]`, каб пераходзіць паміж праектамі, і `X`, каб прапусціць праект і перайсці далей. `/` шукае па шляхах праектаў і назвах артэфактаў, `n` знаходзіць наступнае супадзенне, не змяняючы выбару, а Enter адкрывае канчатковы прагляд шляхоў. Паказаны аб'ём месца з'яўляецца ацэнкай; невымераныя артэфакты і няпоўныя сканаванні пазначаюцца яўна.

<details>
<summary><strong>Прыклад вываду purge</strong></summary>

```text
$ mo purge

Purge Project Artifacts

Select Artifacts to Purge
6.00GB, 2 selected

➤ ● ┌ ~/Projects/website        3.80GB | node_modules | 28d
  ○ └ ~/Projects/website         186MB | dist         | <1d
  ● ┌ ~/Projects/rust-app       2.20GB | target       | 2mo
  ○ └ ~/Projects/rust-app         22MB | dist         | <7d

======================================================================
Purge complete
Estimated space freed: 6.00GB | Items: 2 | Free: 223.5GB
======================================================================
```

</details>

<details>
<summary><strong>Уласныя шляхі для сканавання</strong></summary>

Запусціце `mo purge --paths`, каб наладзіць папкі для сканавання, або рэдагуйце `~/.config/mole/purge_paths` непасрэдна:

```shell
~/Documents/MyProjects
~/Work/ClientA
~/Work/ClientB
```

Калі зададзены ўласныя шляхі, Mole сканіруе толькі гэтыя папкі. Інакш ён выкарыстоўвае папкі па змаўчанні, такія як `~/Projects`, `~/GitHub`, `~/dev`, і падтрымліваемыя папкі з worktree агентаў. Пошук не захоўвае няпоўны вынік. Сканаванне артэфактаў сягае на шэсць узроўняў ніжэй ад кожнай зададзенай каранёвай папкі; для глыбейшых праектаў дадайце бліжэйшую каранёвую папку. Purge выдаляе артэфакты, якія можна сабраць нанова, унутры worktree, але ніколі не выдаляе самі worktree.

</details>

### Усталёўшчыкі (Installer)

`mo installer` знаходзіць файлы DMG, PKG, MPKG, ISO, XIP і ZIP-усталёўшчыкі ў Downloads, Desktop, кэшах Homebrew, iCloud, Mail, Telegram і іншых падтрымліваемых месцах і паказвае памер і крыніцу кожнага элемента перад выдаленнем. Пошук мае агульны ліміт часу: калі сканаванне або праверка метаданых не ўдаецца ці перавышае час чакання, Mole адкідае спіс і завяршаецца, не выбіраючы файлаў. Пашкоджаныя ZIP-архівы і архівы, якія немагчыма прачытаць, прапускаюцца; каранёвыя папкі сканавання могуць быць сімвалічнымі спасылкамі, але сімвалічныя спасылкі ўнутры іх не адсочваюцца; выбраныя файлы непасрэдна перад выдаленнем яшчэ раз правяраюцца на адпаведнасць пацверджанай ідэнтычнасці.

<details>
<summary><strong>Прыклад вываду installer</strong></summary>

```text
$ mo installer

Select Installers to Remove, 3.83GB, 5 selected

➤ ● Photoshop_2024.dmg          1.20GB | Downloads
  ● IntelliJ_IDEA.dmg          850.6MB | Downloads
  ● Illustrator_Setup.pkg      920.4MB | Downloads
  ● PyCharm_Pro.dmg            640.5MB | Homebrew
  ● Acrobat_Reader.dmg         220.4MB | Downloads
  ○ AppCode_Legacy.zip         410.6MB | Downloads

======================================================================
Installers cleaned
Removed 5 installers, freed 3.83GB
======================================================================
```

</details>

### Палягчэнне праграм (Slim)

`mo slim` выдаляе код для Intel, які ўніверсальныя праграмы носяць з сабой на Mac з Apple Silicon. Ён паказвае праграмы, што належаць вам і падпісаныя Developer ID, з памерам кода для Intel у кожнай, і змяняе толькі выбраныя вамі праграмы. Кожная праграма палягчаецца на копіі, і пры гэтым змяняюцца толькі галоўныя выконвальныя файлы і ўкладзены код з уласным подпісам; копія замяняе праграму толькі пасля таго, як у ёй захаваўся код для Apple Silicon і яна прайшла праверкі подпісу кода і Gatekeeper, а арыгінал перамяшчаецца ў Сметніцу. Праграмы з App Store, праграмы Apple, праграмы, якія настроены адкрывацца праз Rosetta, праграмы іншага карыстальніка і запушчаныя праграмы не кранаюцца. Інструменты распрацоўшчыка не патрэбныя, а абнаўленне праграмы вяртае код для Intel.

## Хуткі запуск

<details>
<summary><strong>Наладжванне Raycast і Alfred</strong></summary>

Усталюйце пяць каманд хуткага запуску для Clean, Uninstall, Optimize, Analyze і Status:

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/Mole/main/scripts/setup-quick-launchers.sh | bash
```

Скрыпт дадае каманды Raycast і, калі ёсць налады Alfred, адпаведныя працоўныя працэсы (workflows) Alfred з ключавымі словамі `clean`, `uninstall`, `optimize`, `analyze` і `status`.

Raycast патрабуе аднаго наладжвання ўручную:

1. Адкрыйце **Raycast Settings > Extensions > Script Commands**.
2. Дадайце `~/Library/Application Support/Raycast/script-commands` як папку скрыптоў.
3. Выканайце **Reload Script Directories** у Raycast.

Каманды хуткага запуску самі выяўляюць Terminal, iTerm2, Alacritty, kitty, WezTerm, Ghostty, Hyper, WindTerm і Warp. Задайце `MO_LAUNCHER_APP=<name>`, каб выбраць адзін з іх; таксама можна запускаць Mole непасрэдна ў [Kaku](https://github.com/tw93/Kaku).

</details>

## Супольнасць

Дзякуй усім, хто дапамагаў ствараць Mole. Падпішыцеся на іх. ❤️

<a href="https://github.com/tw93/Mole/graphs/contributors">
  <img src="./CONTRIBUTORS.svg?v=2" alt="Удзельнікі Mole" width="1000" />
</a>

<br/><br/>
Сапраўдныя водгукі карыстальнікаў, якія падзяліліся Mole у 𝕏.

<img src="./docs/img/mole-love.png" alt="Водгукі супольнасці пра Mole" width="1000" />

Глядзіце [відэаўрок пра Mole](https://www.youtube.com/watch?v=UEe9-w4CcQ0) ад PAPAYA 電腦教室.

## Падтрымка

- Самы просты спосаб падтрымаць распрацоўку Mole: набыць [Mole for Mac](https://mole.fit)
- Калі Mole вам дапамог, пастаўце яму зорачку, [падзяліцеся ім](https://x.com/intent/tweet?url=https://github.com/tw93/Mole&text=Mole%20-%20Deep%20clean%20and%20optimize%20your%20Mac.) або адкрыйце issue ці PR
- У мяне два каты, TangYuan і Coke, і калі Mole хоць крыху палягчае вам жыццё, можаце пачаставаць іх <a href="https://cats.tw93.fun?name=Mole" target="_blank">кансервамі 🥩</a>

Гэтыя цудоўныя людзі ўжо пачаставалі 🐱

<a href="https://cats.tw93.fun?name=Mole"><img src="https://raw.githubusercontent.com/tw93/sponsors/main/assets/sponsors.svg" alt="Тыя, хто падтрымаў Mole" width="1000" loading="lazy" /></a>

## Ліцэнзія

Mole распаўсюджваецца з адкрытым зыходным кодам пад ліцэнзіяй GPL-3.0; глядзіце [LICENSE](LICENSE). Любая змененая версія, якой вы дзеліцеся, павінна заставацца пад той жа ліцэнзіяй. Калі вы робіце форк Mole, калі ласка, дайце яму іншую назву і ўкажыце Mole як зыходны праект; глядзіце [TRADEMARK.md](TRADEMARK.md). [Mole for Mac](https://mole.fit) з'яўляецца асобнай прапрыетарнай праграмай, а Mole застаецца надоўга.
