<p align="right"><b>macOS</b> · <a href="https://github.com/tw93/Mole/tree/windows#readme">Windows</a> · <a href="https://github.com/tw93/Mole/tree/linux#readme">Linux</a></p>

<div align="center">
  <h1>Mole</h1>
  <p><b>تنظيف عميق، وإلغاء تثبيت، وتحسين، وتحليل القرص، ومراقبة جهاز Mac. أداة سطر أوامر (CLI) مجانية مفتوحة المصدر، إلى جانب تطبيق Mac.</b></p>
  <p><a href="README.md">English</a> · <a href="README_CN.md">中文</a> · <a href="README_TW.md">繁體</a> · <a href="README_JA.md">日本語</a> · <a href="README_KR.md">한국어</a> · <a href="README_DE.md">Deutsch</a> · <a href="README_FR.md">Français</a> · <a href="README_PL.md">Polski</a> · <a href="README_PT-BR.md">Português</a> · <a href="README_UA.md">Українська</a> · <a href="README_RU.md">Русский</a> · العربية</p>
  <a href="https://github.com/tw93/mole/stargazers"><img src="https://img.shields.io/github/stars/tw93/mole?style=flat-square" alt="Stars"></a>
  <a href="https://github.com/tw93/mole/releases"><img src="https://img.shields.io/github/v/release/tw93/mole?label=version&style=flat-square" alt="Version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL_v3-blue.svg?style=flat-square" alt="License"></a>
  <a href="https://github.com/tw93/mole/commits"><img src="https://img.shields.io/github/commit-activity/m/tw93/mole?style=flat-square" alt="Commits"></a>
  <a href="https://x.com/HiTw93"><img src="https://img.shields.io/badge/follow-Tw93-red?style=flat-square&logo=x" alt="Twitter"></a>
  <a href="https://t.me/+9f9gf4ZrFSQ2OWVl"><img src="https://img.shields.io/badge/chat-Telegram-blueviolet?style=flat-square&logo=Telegram" alt="Telegram"></a>
</div>

<p align="center">
  <img src="./docs/img/big-mole.png" alt="Mole cleanup results" width="1000" />
</p>

> 💡 هذا المستودع هو أداة سطر الأوامر (CLI) المجانية مفتوحة المصدر (`mo`)، والأمر `brew install mole` يثبّت أداة سطر الأوامر وحدها. أما [تطبيق Mole الأصلي لنظامَي Mac وWindows](https://mole.fit/) ففيه ميزات أكثر وهو أسهل في الاستخدام، ويُنزَّل منفصلًا.

## الميزات

- **أدوات سطر أوامر متكاملة**: تجمع ما تقدمه أدوات مثل CleanMyMac وAppCleaner وDaisyDisk وiStat Menus في أمر طرفية واحد
- **تنظيف عميق**: يزيل ذاكرة التخزين المؤقت (cache) والسجلات والبقايا وبيانات التطبيقات اليتيمة لاستعادة مساحة القرص
- **إلغاء تثبيت ذكي**: يزيل التطبيقات مع LaunchAgents والتفضيلات والبقايا المرتبطة بها
- **محلّل القرص**: يعرض استخدام القرص في واجهة طرفية تفاعلية (TUI)، ويعثر على الملفات الكبيرة، ويتنقل بين المجلدات
- **صيانة النظام**: يفرّغ ذاكرة التخزين المؤقت لـ DNS، ويحدّث QuickLook والأيقونات، ويحسّن قواعد بيانات النظام
- **مراقبة حية**: يعرض لحظيًا استخدام المعالج والذاكرة وقراءة القرص وكتابته وحركة الشبكة وإحصاءات العمليات

## البدء السريع

يتطلب Mole نظام macOS 12 أو أحدث، ويعمل على أجهزة Mac بمعالجات Intel وApple Silicon. إذا لم يعد Homebrew يدعم إصدار macOS لديك، فاستخدم التثبيت عبر السكربت بدلًا منه.

**التثبيت عبر Homebrew**

```bash
brew install mole
```

**أو عبر السكربت**

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash
```

**عبر وكيل ذكاء اصطناعي**

قل لوكيلك:

> Install Mole for me by reading https://raw.githubusercontent.com/tw93/Mole/main/llms.txt

أو ثبّت المهارة (skill) بنفسك. معها يعرض Claude Code وCodex وCursor وغيرها من الوكلاء كل عملية تنظيف مع `--dry-run` قبل حذف أي شيء، ويتركون لك إلغاء تثبيت التطبيقات والخطوات التي تحتاج صلاحيات المسؤول. حدّثها بالأمر `npx skills update -g -y`.

```bash
npx skills add tw93/Mole -a claude-code codex cursor -g -y
```

كإضافة (plugin) في البرنامج المضيف: `/plugin marketplace add tw93/Mole` ثم `/plugin install mole@mole` في Claude Code، أو `codex plugin marketplace add tw93/Mole` ثم `codex plugin add mole@mole` في Codex، أو `dsh plugin --profile <name> add dsh-mole` في DeepSeek Harness.

**التشغيل**

```bash
mo                           # القائمة التفاعلية
mo clean                     # تنظيف عميق + بقايا التطبيقات المحذوفة سابقًا
mo uninstall                 # إزالة التطبيقات المثبتة + بقاياها
mo optimize                  # تحديث ذاكرة التخزين المؤقت والخدمات
mo analyze                   # مستكشف مرئي للقرص (أو 'mo analyse')
mo status                    # لوحة حية لصحة النظام
mo purge                     # تنظيف مخرجات بناء المشاريع
mo installer                 # العثور على ملفات التثبيت وإزالتها
mo slim                      # إزالة شيفرة Intel من التطبيقات العامة (universal)

mo touchid                   # إعداد Touch ID للأمر sudo
mo completion                # إعداد الإكمال التلقائي بزر Tab في الصدفة
mo update                    # تحديث Mole
mo update --nightly          # التحديث إلى أحدث بناء غير مُصدَر من main، للتثبيت عبر السكربت فقط
mo remove                    # إزالة Mole من النظام
mo --help                    # عرض المساعدة
mo --version                 # عرض الإصدار المثبت
```

**المعاينة بأمان**

```bash
mo clean --dry-run
mo uninstall --dry-run
mo optimize --dry-run
mo purge --dry-run
mo installer --dry-run
mo slim --dry-run
mo history
mo history --json

mo clean --dry-run --debug   # معاينة + سجلات مفصلة
mo optimize --whitelist      # إدارة قواعد التحسين المحمية
mo clean --whitelist         # إدارة ذاكرة التخزين المؤقت المحمية
mo purge --paths             # إعداد مجلدات فحص المشاريع
mo analyze /Volumes          # تحليل الأقراص الخارجية فقط
mo analyze /private/tmp      # مراجعة المجلدات المؤقتة التي يملكها المستخدم
```

<details>
<summary><strong>خيارات تثبيت أخرى</strong></summary>

لتثبيت إصدار محدد، مرّر أي وسم (tag) من [صفحة الإصدارات](https://github.com/tw93/mole/releases)، مع الحرف `V` في أوله أو بدونه. ولمتابعة فرع التطوير بدلًا من ذلك، مرّر `main`:

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash -s -- 1.75.0
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash -s -- main
```

يثبّت `main` شيفرة غير مُصدَرة من الفرع الافتراضي، فتوقّع بعض المشكلات. ولا يزال `latest` يعمل اسمًا بديلًا قديمًا لـ `main`؛ ورغم اسمه فإنه لا يثبّت أحدث إصدار مستقر.

يثبّت السكربت عادةً في `/usr/local/bin`، وقد يطلب ذلك كلمة مرور المسؤول. ثبّت في مجلد يملكه المستخدم إذا أردت أن تعمل أوامر `mo update` لاحقًا دون كلمة مرور:

```bash
mkdir -p "$HOME/.local/bin"
curl -fsSL https://raw.githubusercontent.com/tw93/mole/main/install.sh | bash -s -- --prefix "$HOME/.local/bin"
export PATH="$HOME/.local/bin:$PATH"
```

أضف سطر تصدير `PATH` نفسه إلى `~/.zshrc` أو إلى ملف إعدادات الصدفة لديك حتى يعمل في الطرفيات الجديدة. يحدّث Mole التثبيت الذي شغّلته، لذا يواصل استخدام هذا المجلد. وقد تظل الأوامر التي تغيّر ملفات يملكها النظام تطلب صلاحيات المسؤول.

**Nix**

على macOS، يمكن لمستخدمي Nix تثبيت الـ flake من `main`، وهو يحتوي على تغييرات غير مُصدَرة:

```bash
nix profile install github:tw93/mole/main#mole
nix profile upgrade mole
nix profile remove mole
```

للتثبيت التصريحي، أضف `github:tw93/mole/main` مدخلًا (input) للـ flake واستخدم حزمته `packages.${system}.mole`. حدّث Mole أو أزله عبر Nix؛ إذ لا يغيّر `mo update` و`mo remove` التثبيتات التي يديرها Nix.

</details>

**على Windows** ([Windows CLI](https://github.com/tw93/Mole/tree/windows#readme))

```powershell
iwr -useb https://raw.githubusercontent.com/tw93/Mole/windows/quick-install.ps1 | iex
```

**على Linux** ([Linux CLI](https://github.com/tw93/Mole/tree/linux#readme))

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/Mole/linux/install.sh | bash
```

لا يُوزَّع Mole إلا عبر Homebrew وهذا المستودع و[mole.fit](https://mole.fit/). أما `molemac.com` و`moleapp.net` و`molefit.com` و`macmole.fit` فليست Mole، وتطبيق Windows على `mole.bluecatbot.com` مشروع مجتمعي منفصل.

## الأمان

يستطيع Mole حذف الملفات، لذا يتحقق من المسارات، ويحمي المواقع المشتركة وتلك التي يملكها النظام، ويطلب التأكيد حين يحتاج الإجراء إلى ذلك. وعندما لا يستطيع Mole إثبات أن تغيير عنصر ما آمن، فإنه يتخطاه أو يرفضه.

- الأوامر `clean` و`uninstall` و`purge` و`installer` و`slim` و`remove` قد تحذف ملفات، لذا راجعها أولًا مع `--dry-run` وأضف `--debug` عند الحاجة
- شغّل Mole دون `sudo`؛ فهو يطلب صلاحيات المسؤول عند الحاجة فقط
- ترسل الأوامر `mo uninstall` و`mo analyze` و`mo slim` المحذوفات إلى سلة المهملات افتراضيًا بعد التأكيد؛ أما `clean` و`purge` و`installer` فتحذف نهائيًا. ويتخطى `mo uninstall --permanent` سلة المهملات
- يُسجَّل نشاط التنظيف في `~/Library/Logs/mole/operations.log`؛ راجعه بالأمر `mo history` أو عطّله بالمتغير `MO_NO_OPLOG=1`
- احمِ ذاكرة التخزين المؤقت بالأمر `mo clean --whitelist`، أو عناصر الصيانة بالأمر `mo optimize --whitelist`
- إذا تعذّرت قراءة ملف القائمة البيضاء (whitelist)، تتوقف الأوامر `clean` و`purge` و`optimize` بدلًا من العمل دونه

راجع [SECURITY.md](SECURITY.md) و[SECURITY_AUDIT.md](SECURITY_AUDIT.md) لإرشادات الإبلاغ وحدود الأمان والقيود الحالية.

## الإعدادات

يعمل Mole دون أي إعدادات. تكيّفه متغيرات البيئة التالية مع الأقراص البطيئة أو أقراص الشبكة والسحابة الموصولة المتعثرة؛ ولا ترفع مهلة إلا عندما يبلغ Mole أن خطوة ما تجاوزت مهلتها.

- المتغير `MOLE_TIMEOUT_QUICK_DETECT_SEC` (2): فحص توفر الأوامر
- المتغير `MOLE_TIMEOUT_SHORT_QUERY_SEC` (3): الاستعلامات الخفيفة مثل `df` و`tmutil status`
- المتغير `MOLE_TIMEOUT_MEDIUM_PROBE_SEC` (5): الفحوص التي تمر على شجرة مجلدات أو تتصل بالشبكة
- المتغير `MOLE_TIMEOUT_PKG_LIST_SEC` (10): قوائم مدير الحزم مثل `brew list`
- المتغير `MOLE_TIMEOUT_PKG_CLEANUP_SEC` (20): عمليات تنظيف ذاكرة التخزين المؤقت التي تمر على القرص
- المتغير `MOLE_TIMEOUT_DISK_VERIFY_SEC` (30): التحقق من نظام الملفات وإصلاحه
- المتغير `MOLE_TIMEOUT_HINT_SCAN_SEC` (15): فحوص مجلدات المستخدم غير المحدودة
- المتغير `MOLE_CLOUD_OFFICE_SECTION_BUDGET_SEC` (300): المهلة الإجمالية لقسم تنظيف السحابة وOffice

الرقم بين القوسين هو القيمة الافتراضية بالثواني. مثلًا، لإعطاء الفحوص وقتًا أطول على قرص بطيء:

```bash
MOLE_TIMEOUT_HINT_SCAN_SEC=60 MOLE_TIMEOUT_MEDIUM_PROBE_SEC=15 mo clean
```

## تفاصيل الميزات

الأمثلة التالية مختصرة. وتعتمد العناصر المتاحة وأحجامها وأسباب تخطيها على جهاز Mac لديك.

### التنظيف (Clean)

يراجع `mo clean` ذاكرة التخزين المؤقت المعروف أنها آمنة، والسجلات، والملفات المؤقتة، ومخرجات أدوات التطوير، وبقايا التطبيقات التي لم تعد مثبتة. ويفرّغ `~/.Trash` (سلة المهملات) افتراضيًا؛ وللاحتفاظ بها، اختر Trash في `mo clean --whitelist`، وهي القائمة نفسها التي تحمي ذاكرة التخزين المؤقت التي تريد الإبقاء عليها. ولا تُفرَّغ معها سلال المهملات على الأقراص مثل `/Volumes/*/.Trashes`. وتُحفظ الاختيارات في `~/.config/mole/whitelist`. قبل إضافة مسارات مخصصة، افتح القائمة واضغط Enter لحفظ الاختيارات، ثم أضف مسارًا واحدًا في كل سطر. ويحل الملف الموجود محل القيم الافتراضية الاختيارية؛ وتبقى حمايات الأمان المدمجة سارية.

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

### إلغاء التثبيت (Uninstall)

يزيل `mo uninstall` تطبيقًا مثبتًا مع الملفات المرتبطة به التي يستطيع Mole ردّها إلى ذلك التطبيق. ويحتفظ بالبيانات المشتركة إذا كانت نسخة مثبتة أخرى لا تزال تستخدمها. وإذا كان التطبيق قد حُذف بالفعل، فاستخدم `mo clean` للبحث عن بقاياه.

البيانات المخزنة تحت معرّف التطبيق نفسه، مثل الحاوية (container) والإعدادات وتخزين الويب، تُزال مع التطبيق؛ أما البيانات الشخصية الأخرى التي يُعثر عليها بالاسم فيُحتفظ بها افتراضيًا، ويحتفظ `mo uninstall --keep-data` بها كلها. اضغط `D` في معاينة الإزالة لاختيار مسارات بيانات بعينها. ويبدأ `mo uninstall --with-data` وتلك البيانات مختارة، باستثناء ملفات تعريف المتصفحات وحاويات App Group؛ وتعرضها المعاينة منفصلة، ولا يزال `D` يتيح لك الاحتفاظ بأي مسار. بعد الإزالة، تُعرض الإشارات الموجودة في إعدادات الصدفة أو Hook أو MCP بالملف والسطر فقط؛ ولا يعدّل Mole تلك الإعدادات.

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

### التحسين (Optimize)

يشغّل `mo optimize` صيانة محدودة النطاق لخدمات Finder والشبكة وقواعد البيانات وmacOS المدعومة. وتُتخطى المهام غير الضرورية، أو غير الآمنة في تلك اللحظة، أو غير المتاحة، مع ذكر السبب. استخدم `mo optimize --whitelist` لاستثناء مهام أو أنماط مسارات، مثل صورة قرص موصولة لفترة طويلة في `/Volumes/mail` لا ينبغي أن تظهر مرشحةً للفصل.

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

### تحليل القرص (Analyze)

يفتح `mo analyze` مستكشفًا للقرص داخل الطرفية. ويدعم أسهم لوحة المفاتيح والتنقل بأسلوب Vim، والتصفية، والاختيار المتعدد، والمعاينة في Finder، والنقل إلى سلة المهملات بعد التأكيد. وتُتخطى الأقراص الخارجية في النظرة العامة الافتراضية؛ افحصها بالأمر `mo analyze /Volumes` أو بمسار وصل محدد. استخدم `mo analyze /private/tmp` لمراجعة الملفات المؤقتة التي يملكها المستخدم دون أن تتحول إلى أهداف تنظيف تلقائي. تَعُدّ عمليات الفحص ملفًا بملف نُسخَ APFS التي تتشارك كل الكتل مرة واحدة؛ أما التقديرات السريعة للمجلدات فقد تَعُدّ الكتل المشتركة أكثر من مرة.

الحجم الذي ينتهي بالعلامة `+` يحتوي على البايتات المقيسة من فحص جزئي؛ و`unknown` يعني أنه تعذّر قياس الحجم. والنتائج التي انقطعت بسبب أعطال مؤقتة مثل تجاوز المهلة لا تحل محل القياسات الكاملة المحفوظة، ويمكن لتحديث لاحق أن يستعيد البيانات الناقصة. أما المجلدات التي لا يسمح macOS للطرفية بقراءتها فتبقى جزئية حتى تتغير صلاحيات الوصول. تعرض قائمة الطرفية أكبر 30 عنصرًا، لذا قد يقع عنصر غير مقروء خارج تلك القائمة؛ ومع ذلك يشير المجموع إلى أن الفحص جزئي. ويتضمن مخرج JSON للمجلد كل العناصر التي فُحصت.

يتضمن `mo analyze --json /path` الحقل `scan_status` في النتيجة وفي كل عنصر: `complete` أو `partial` أو `unavailable`. والأحجام الرقمية تحتوي على البايتات المقيسة؛ والصفر مع `unavailable` لا يعني أن المجلد فارغ. وتنتهي عمليات الفحص الجزئي بنجاح رغم ذلك، لذا ينبغي للأتمتة أن تفحص `scan_status`. ويسري الاكتمال ضمن استثناءات الفحص الحالية في Mole، ولا تعد بلقطة ذرّية (atomic snapshot) لنظام الملفات.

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

### حالة النظام (Status)

الأمر `mo status` لوحة للقراءة فقط تعرض العتاد، وضغط النظام، ونشاط القرص، وحركة الشبكة، والطاقة، والعمليات.

عندما يستخدم مسار IPv4 الافتراضي نفقًا (tunnel)، تستخدم رسوم الشبكة معدلات تلك الواجهة لتجنب احتساب الحركة نفسها مرة أخرى على الواجهة الفعلية الحاملة لها. ويحتفظ مخرج JSON بمعدلات كل واجهة، ومنها النفق الذي يمر عبره المسار؛ وتبقى الأنفاق الخاملة غير الافتراضية مخفية.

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

تجمع درجة الصحة بين المعالج والذاكرة وسعة القرص وحالة SMART وقراءة القرص وكتابته والحرارة وحالة البطارية ومدة التشغيل، مع نطاقات ملوّنة. اضغط `k` لإظهار القط أو إخفائه، و`c` للتنقل بين أعداد أنوية المعالج المعروضة، أو `q` للخروج؛ وتُحفظ تفضيلات العرض.

<details>
<summary><strong>JSON وNDJSON وتنبيهات العمليات</strong></summary>

- يعيد `mo analyze --json ~/Documents` تقرير قرص لمرة واحدة بصيغة JSON
- يعيد `mo status --json` لقطة حالة لمرة واحدة بصيغة JSON
- يتحول `mo status | jq '.health_score'` إلى JSON تلقائيًا عند تمرير المخرج عبر أنبوب (pipe)
- يبث `mo status --watch --interval 2s` بيانات JSON مفصولة بأسطر جديدة من مجمّع بيانات جاهز
- يعيد `mo history --json` نشاط التنظيف بصيغة JSON. وتتضمن الجلسات `run_id` (سلسلة نصية غير شفافة، فارغة إذا لم تُسجَّل هوية) و`attribution`: إما `run` للتشغيلات المعرّفة، أو `command` للتجميع القديم حسب الأمر، أو `ambiguous` عندما لا تستطيع العلامات القديمة التمييز بين الانقطاع والتشغيلات المتداخلة. وتبقى الإجراءات المسجلة متاحة؛ لكن الأعداد الملتبسة لا يمكن نسبتها بدقة إلى تشغيلات بعينها. والقيمة الفارغة في `ended_at` تعني أنه لم تُسجَّل علامة نهاية
- يعيد `mo uninstall --list` التطبيقات المثبتة بصيغة JSON مع `name` و`bundle_id` و`source` و`uninstall_name` و`path` و`size`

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

تشخيصات العمليات الميتة (zombie) للقراءة فقط، ولا تؤثر في درجة الصحة ولا تُنهي العمليات. قبل أن
يحصل Mole على عيّنة عمليات ناجحة، تُحذف الحقول `process_collected_at` و`process_stale` و`zombie_count`
و`zombie_parents_complete` وتكون قيمة `zombie_parents` هي `null`. وتعيد اللقطات السريعة أو لقطات المراقبة اللاحقة
استخدام آخر عيّنة ناجحة مع قيمة `process_collected_at` الأصلية وتضبط
`process_stale: true`؛ أما عيّنة العمليات الحية فتضبطها على `false`. والعدد `0` يعني أن Mole قاس
ولم يجد عمليات ميتة. وتحتوي ملخصات العمليات الأم على ثلاثة مالكين معروفين على الأكثر؛
و`zombie_parents_complete: false` تعني أن تحديد العمليات الأم كان غير متاح أو غير مكتمل أو مقتطعًا.

إذا فشل أحد المجمّعات، يظل `mo status --json` يطبع المقاييس التي جُمعت، ويبلغ عن
الفشل في stderr، وينتهي بنجاح، بالطريقة نفسها التي يواصل بها `--watch` البث. وينتهي بالرمز 1
عندما لا يتوفر أي من مقاييس المعالج أو الذاكرة أو القرص أو العمليات، أو عندما يفشل مخرج JSON.

يدعم Status أيضًا تنبيهات للقراءة فقط للعمليات التي تبقى فوق حد معيّن لاستخدام المعالج. استخدم `--proc-cpu-threshold` أو `--proc-cpu-window` أو `--proc-cpu-alerts=false` لضبطها أو تعطيلها.

</details>

### تنظيف المشاريع (Purge)

يعثر `mo purge` على مخرجات المشاريع القابلة لإعادة البناء مثل `node_modules` و`target` و`.build` و`build` و`dist`. ويجمّعها حسب المشروع ويحذف نهائيًا العناصر التي تؤكدها فقط. والمخرجات التي شهدت نشاطًا على ملفاتها في آخر 7 أيام، أو نشاطًا لا يستطيع Mole التحقق منه، تكون غير مختارة افتراضيًا. يستخدم Mole الأداة `fd` إن توفرت ويرجع إلى `find`، ويحمي المجلدات التي تحتوي على ملفات أزواج مفاتيح النشر، أو مستودعات Git متداخلة، أو ملفات يتتبعها Git. وتتطلب التشغيلات غير التفاعلية `mo purge --yes`؛ استخدم `mo purge --dry-run` لمراجعة المرشحين أولًا.

استخدم Page Up/Down أو `h`/`l` للتنقل صفحةً، و`[`/`]` للقفز بين المشاريع، و`X` لتخطي مشروع والانتقال إلى التالي. يبحث `/` في مسارات المشاريع وأسماء المخرجات، ويعثر `n` على النتيجة التالية دون تغيير الاختيارات، ويفتح Enter المراجعة النهائية للمسارات. والمساحة المعروضة تقديرية؛ ويُشار صراحةً إلى المخرجات غير المقيسة والفحوص غير المكتملة.

<details>
<summary><strong>مثال على مخرج Purge</strong></summary>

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
<summary><strong>مسارات فحص مخصصة</strong></summary>

شغّل `mo purge --paths` لإعداد مجلدات الفحص، أو عدّل `~/.config/mole/purge_paths` مباشرة:

```shell
~/Documents/MyProjects
~/Work/ClientA
~/Work/ClientB
```

عند إعداد مسارات مخصصة، لا يفحص Mole إلا تلك المجلدات. وإلا فإنه يستخدم المسارات الافتراضية مثل `~/Projects` و`~/GitHub` و`~/dev` وحاويات أشجار العمل (worktrees) المدعومة الخاصة بالوكلاء. ولا يحفظ الاكتشاف نتيجة غير مكتملة. وتصل فحوص المخرجات إلى ستة مستويات تحت كل جذر مُعَدّ؛ أضف جذرًا أقرب للمشاريع الأعمق. ويزيل Purge المخرجات القابلة لإعادة البناء داخل أشجار العمل، لا أشجار العمل نفسها أبدًا.

</details>

### ملفات التثبيت (Installer)

يعثر `mo installer` على ملفات DMG وPKG وMPKG وISO وXIP وملفات ZIP الخاصة بالتثبيت في التنزيلات (Downloads) وسطح المكتب (Desktop) وذاكرة التخزين المؤقت لـ Homebrew وiCloud وMail وTelegram وغيرها من المواقع المدعومة، ويعرض حجم كل عنصر ومصدره قبل الإزالة. وللاكتشاف حد زمني تراكمي: إذا فشل فحص أو استعلام بيانات وصفية أو تجاوز مهلته، يتخلّى Mole عن القائمة وينتهي دون اختيار أي ملف. وتُتخطى أرشيفات ZIP التالفة وغير المقروءة، وتُدعَم جذور الفحص التي هي روابط رمزية لكن لا تُتبَع الروابط الرمزية التي تحتها، وتُفحص الملفات المختارة مرة أخرى مقابل هويتها المؤكدة عند حد الحذف.

<details>
<summary><strong>مثال على مخرج Installer</strong></summary>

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

### التنحيف (Slim)

يزيل `mo slim` شيفرة Intel التي تحملها التطبيقات العامة (universal) على أجهزة Mac بمعالجات Apple Silicon. ويعرض التطبيقات التي تملكها والموقّعة بمعرّف Developer ID، مع حجم شيفرة Intel في كل تطبيق، ولا يغيّر إلا التطبيقات التي تختارها. يُنحَّف كل تطبيق على نسخة منه، فلا يمس إلا الملفات التنفيذية الرئيسية والشيفرة المتداخلة التي تحمل توقيعها الخاص؛ ولا تحل النسخة محل التطبيق إلا بعد أن تحتفظ بشيفرة Apple Silicon وتجتاز فحوص توقيع الشيفرة وGatekeeper، وتُنقل النسخة الأصلية إلى سلة المهملات. ولا تُمس تطبيقات App Store، وتطبيقات Apple، والتطبيقات المضبوطة على الفتح باستخدام Rosetta، والتطبيقات التي يملكها مستخدم آخر، والتطبيقات قيد التشغيل. ولا يحتاج إلى أدوات تطوير، ويعيد تحديث التطبيق شيفرة Intel إليه.

## المشغّلات السريعة

<details>
<summary><strong>إعداد Raycast وAlfred</strong></summary>

ثبّت خمسة مشغّلات لـ Clean وUninstall وOptimize وAnalyze وStatus:

```bash
curl -fsSL https://raw.githubusercontent.com/tw93/Mole/main/scripts/setup-quick-launchers.sh | bash
```

يضيف السكربت أوامر Raycast، وعند وجود تفضيلات Alfred يضيف سير عمل (workflows) مطابقة في Alfred بالكلمات المفتاحية `clean` و`uninstall` و`optimize` و`analyze` و`status`.

يحتاج Raycast إلى إعداد يدوي واحد:

1. افتح **Raycast Settings > Extensions > Script Commands**.
2. أضف `~/Library/Application Support/Raycast/script-commands` مجلدًا للسكربتات.
3. شغّل **Reload Script Directories** في Raycast.

تكتشف المشغّلات تلقائيًا Terminal وiTerm2 وAlacritty وkitty وWezTerm وGhostty وHyper وWindTerm وWarp. اضبط `MO_LAUNCHER_APP=<name>` لاختيار واحد منها؛ ويمكنك أيضًا تشغيل Mole مباشرة في [Kaku](https://github.com/tw93/Kaku).

</details>

## المجتمع

شكرًا لكل من ساعد في بناء Mole. تابِعهم. ❤️

<a href="https://github.com/tw93/Mole/graphs/contributors">
  <img src="./CONTRIBUTORS.svg?v=2" alt="Mole contributors" width="1000" />
</a>

<br/><br/>
آراء حقيقية من مستخدمين شاركوا Mole على 𝕏.

<img src="./docs/img/mole-love.png" alt="Community feedback on Mole" width="1000" />

شاهد [الفيديو التعليمي لـ Mole](https://www.youtube.com/watch?v=UEe9-w4CcQ0) من إعداد PAPAYA 電腦教室.

## الدعم

- الحصول على [Mole for Mac](https://mole.fit) هو أكثر الطرق مباشرةً لدعم تطوير Mole
- تبحث عن Mole لجهاز iPhone؟ تعرّف على [Yado](https://yado.house/)، وهو تطبيق Mac لتنظيف جهاز iPhone وإدارته.
- إذا ساعدك Mole، فامنحه نجمة، أو [شاركه](https://x.com/intent/tweet?url=https://github.com/tw93/Mole&text=Mole%20-%20Deep%20clean%20and%20optimize%20your%20Mac.)، أو افتح بلاغًا (issue) أو طلب دمج (PR)
- لديّ قطتان، TangYuan وCoke، وإذا جعل Mole حياتك أسهل قليلًا، فلا تتردد في إهدائهما <a href="https://cats.tw93.fun?name=Mole" target="_blank">علب طعام 🥩</a>

وقد فعل ذلك هؤلاء الرائعون 🐱

<a href="https://cats.tw93.fun?name=Mole"><img src="https://raw.githubusercontent.com/tw93/sponsors/main/assets/sponsors.svg" alt="Mole supporters" width="1000" loading="lazy" /></a>

## الترخيص

برنامج Mole مفتوح المصدر بموجب ترخيص GPL-3.0؛ راجع [LICENSE](LICENSE). وأي نسخة معدّلة تشاركها يجب أن تبقى تحت الترخيص نفسه. إذا أنشأت تفرّعًا (fork) من Mole، فاستخدم اسمًا مختلفًا واذكر Mole مصدرًا أصليًا؛ راجع [TRADEMARK.md](TRADEMARK.md). أما [Mole for Mac](https://mole.fit) فتطبيق منفصل مغلق المصدر، وMole باقٍ هنا على المدى الطويل.
