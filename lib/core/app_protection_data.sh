#!/bin/bash
# Mole - Application Protection Data
# Static bundle ID and pattern lists, sourced by lib/core/app_protection.sh.
# Keep this file data-only. Logic belongs in app_protection.sh.

set -euo pipefail

if [[ -n "${MOLE_APP_PROTECTION_DATA_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_APP_PROTECTION_DATA_LOADED=1

# Application Management

# Detailed list for uninstall protection (lazy-loaded into SYSTEM_CRITICAL_REGEX).
# Critical system components protected from uninstallation
# Note: We explicitly list system components instead of using "com.apple.*" wildcard
# to allow uninstallation of user-installed Apple apps (Xcode, Final Cut Pro, etc.)
readonly SYSTEM_CRITICAL_BUNDLES=(
    # Core system applications (in /System/Applications/)
    "com.apple.finder"
    "com.apple.dock"
    "com.apple.Safari"
    "com.apple.mail"
    "com.apple.systempreferences"
    "com.apple.SystemSettings"
    "com.apple.Settings*"
    "com.apple.controlcenter*"
    "com.apple.Spotlight"
    "com.apple.notificationcenterui"
    "com.apple.loginwindow"
    "com.apple.Preview"
    "com.apple.TextEdit"
    "com.apple.Notes"
    "com.apple.reminders"
    "com.apple.iCal"
    "com.apple.AddressBook"
    "com.apple.Photos"
    "com.apple.AppStore"
    "com.apple.calculator"
    "com.apple.Dictionary"
    "com.apple.ScreenSharing"
    "com.apple.ActivityMonitor"
    "com.apple.Console"
    "com.apple.DiskUtility"
    "com.apple.KeychainAccess"
    "com.apple.DigitalColorMeter"
    "com.apple.grapher"
    "com.apple.Terminal"
    "com.apple.ScriptEditor2"
    "com.apple.VoiceOverUtility"
    "com.apple.BluetoothFileExchange"
    "com.apple.print.PrinterProxy"
    "com.apple.systempreferences*"
    "com.apple.SystemProfiler"
    "com.apple.FontBook"
    "com.apple.ColorSyncUtility"
    "com.apple.audio.AudioMIDISetup"
    "com.apple.DirectoryUtility"
    "com.apple.NetworkUtility"
    "com.apple.exposelauncher"
    "com.apple.MigrateAssistant"
    "com.apple.RAIDUtility"
    "com.apple.BootCampAssistant"

    # /System/Applications additions surfaced by the 2026-08 bundle drift
    # audit on macOS 26. IDs are matched case-sensitively, so the lowercase
    # variants below are the exact values those bundles report.
    "com.apple.apps.launcher"
    "com.apple.backup.launcher"
    "com.apple.bootcampassistant"
    "com.apple.Chess"
    "com.apple.clock"
    "com.apple.FaceTime"
    "com.apple.findmy"
    "com.apple.freeform"
    "com.apple.games"
    "com.apple.GenerativePlaygroundApp"
    "com.apple.helpviewer"
    "com.apple.Home"
    "com.apple.Image_Capture"
    "com.apple.journal"
    "com.apple.Magnifier"
    "com.apple.Maps"
    "com.apple.mobilephone"
    "com.apple.MobileSMS"
    "com.apple.news"
    "com.apple.Passwords"
    "com.apple.PhotoBooth"
    "com.apple.printcenter"
    "com.apple.QuickTimePlayerX"
    "com.apple.ScreenContinuity"
    "com.apple.screenshot.launcher"
    "com.apple.shortcuts"
    "com.apple.siri.launcher"
    "com.apple.Stickies"
    "com.apple.stocks"
    "com.apple.TV"
    "com.apple.VoiceMemos"
    "com.apple.weather"

    # System services and daemons
    "com.apple.SecurityAgent"
    "com.apple.CoreServices*"
    "com.apple.SystemUIServer"
    "com.apple.backgroundtaskmanagement*"
    "com.apple.loginitems*"
    "com.apple.sharedfilelist*"
    "com.apple.sfl*"
    "com.apple.coreservices*"
    "com.apple.metadata*"
    "com.apple.MobileSoftwareUpdate*"
    "com.apple.SoftwareUpdate*"
    "com.apple.installer*"
    "com.apple.frameworks*"
    "com.apple.security*"
    "com.apple.keychain*"
    "com.apple.trustd*"
    "com.apple.securityd*"
    "com.apple.cloudd*"
    "com.apple.iCloud*"
    "com.apple.WiFi*"
    "com.apple.airport*"
    "com.apple.Bluetooth*"

    # Input methods (system built-in)
    "com.apple.inputmethod.*"
    "com.apple.inputsource*"
    "com.apple.TextInput*"
    "com.apple.CharacterPicker*"
    "com.apple.PressAndHold*"

    # Legacy pattern-based entries (non com.apple.*)
    "loginwindow"
    "dock"
    "systempreferences"
    "finder"
    "safari"
    "backgroundtaskmanagementagent"
    "keychain*"
    "security*"
    "bluetooth*"
    "wifi*"
    "network*"
    "tcc"
    "notification*"
    "accessibility*"
    "universalaccess*"
    "HIToolbox*"
    "textinput*"
    "TextInput*"
    "keyboard*"
    "Keyboard*"
    "inputsource*"
    "InputSource*"
    "keylayout*"
    "KeyLayout*"
    "GlobalPreferences"
    ".GlobalPreferences"
)

# Apple apps that CAN be uninstalled (from App Store or developer.apple.com)
readonly APPLE_UNINSTALLABLE_APPS=(
    "com.apple.dt.*"      # Xcode, Instruments, FileMerge
    "com.apple.FinalCut*" # Final Cut Pro
    "com.apple.Motion"
    "com.apple.Compressor"
    "com.apple.logic*"      # Logic Pro
    "com.apple.garageband*" # GarageBand
    "com.apple.iMovie"
    "com.apple.iWork.*" # Pages, Numbers, Keynote
    "com.apple.MainStage*"
    "com.apple.server.*"    # macOS Server
    "com.apple.Playgrounds" # Swift Playgrounds
)

# Vendor-managed security / MDM apps must use their official uninstallers.
# Shape: vendor|bundle-prefixes-comma-separated|name-fragments-comma-separated
readonly OFFICIAL_UNINSTALLER_RULES=(
    "ESET|com.eset.|eset management agent,eset remote administrator agent,eset endpoint security,eset endpoint antivirus"
    "Jamf|com.jamf.,com.jamfsoftware.|jamf connect,jamf protect,jamf self service"
    "CrowdStrike|com.crowdstrike.|crowdstrike,falcon"
    "SentinelOne|com.sentinelone.,com.sentinel-labs.|sentinelone,sentinel agent"
    "GlobalProtect|com.paloaltonetworks.|globalprotect"
    "Cisco|com.cisco.anyconnect,com.cisco.secureclient|cisco secure client,cisco anyconnect"
    "Alibaba Cloud Security|com.alibaba.security.|"
    # Ids and vendors match Mole Mac's officialUninstallerRules. Each of these
    # leaves a daemon, helper or system extension that only the vendor's own
    # tool removes, so Mole points to it instead of trashing the app. A wrong
    # id matches nothing; a match only refuses. TeamViewer: UninstallTeamViewer
    # (maintainer 2026-11-01). Bitdefender, Intego, Norton and Trend Micro ids
    # are unconfirmed leads, as in Mole Mac. com.bitdefender.vpn: Endpoint
    # Security self-protection refuses any other process deleting its files
    # (Mole Mac 26e409f4b); the App Store com.bitdefender.iosvpn stays ordinary.
    "Adobe Genuine Service|com.adobe.gcclient,gocart.|adobe genuine service"
    "Avast|com.avast.aafm,com.avast.avast,com.avast.hub|"
    "AVG|com.avg.hub|avgantivirus,avg antivirus"
    "Malwarebytes|com.malwarebytes.mbam|"
    "TeamViewer|com.teamviewer.|"
    "Bitdefender|com.bitdefender.antivirusformac,com.bitdefender.vpn|"
    "Intego|com.intego.virusbarrier.,com.intego.virusbarrier-,com.intego.app.netbarrier|"
    "Kaspersky|com.kaspersky.kav|"
    "Norton|com.symantec.nfm|"
    "Trend Micro|com.trendmicro.tmsm,com.trendmicro.icore|"
)

# Endpoint-security / EDR / MDM agent bundle-id prefixes. Their per-user Darwin
# caches under /private/var/folders must never be deleted: removing anything
# inside a sensor's container trips tamper detection (e.g. CrowdStrike
# "MacFalconSensorTamper", MITRE T1562.001) that corporate security reports as
# malware. Keep in sync with the EDR/MDM vendors in the first block of
# OFFICIAL_UNINSTALLER_RULES above (ESET through Alibaba Cloud Security). The
# consumer antivirus, TeamViewer and Adobe rows below them only route uninstall
# to the vendor tool, and several of their ids are unconfirmed leads, so they
# are not evidence for protecting caches.
# Consumed by is_endpoint_security_cache_path() in app_protection.sh.
readonly ENDPOINT_SECURITY_BUNDLE_PREFIXES=(
    "com.crowdstrike."
    "com.sentinelone."
    "com.sentinel-labs."
    "com.eset."
    "com.jamf."
    "com.jamfsoftware."
    "com.paloaltonetworks."
    "com.cisco.anyconnect"
    "com.cisco.secureclient"
    "com.alibaba.security."
)

# Applications with sensitive data; protected during cleanup but removable
readonly DATA_PROTECTED_BUNDLES=(
    # Input Methods (protected during cleanup, uninstall allowed)
    "com.tencent.inputmethod.QQInput"
    "com.sogou.inputmethod.*"
    "com.baidu.inputmethod.*"
    "com.googlecode.rimeime.*"
    "im.rime.*"
    "*.inputmethod"
    "*.InputMethod"
    "*IME"

    # System Utilities & Cleanup
    "com.nektony.*"
    "com.macpaw.*"
    "com.freemacsoft.AppCleaner"
    "com.omnigroup.omnidisksweeper"
    "com.daisydiskapp.*"
    "com.tunabellysoftware.*"
    "com.grandperspectiv.*"
    "com.binaryfruit.*"

    # Password Managers
    "com.1password.*"
    "com.agilebits.*"
    "com.lastpass.*"
    "com.dashlane.*"
    "com.bitwarden.*"
    "com.keepassx.*"
    "org.keepassx.*"
    "org.keepassxc.*"
    "pw.buttercup.*"
    "in.sinew.Enpass*"
    "in.sinew.enpass*"
    "com.enpass.*"
    "com.strongbox.*"
    "com.strongboxsafe.*"
    "com.markmcguill.strongbox*"
    "ch.protonmail.pass*"
    "me.proton.pass*"
    "com.authy.*"
    "com.yubico.*"

    # IDEs & Editors
    "com.jetbrains.*"
    "JetBrains*"
    "com.microsoft.VSCode"
    "com.visualstudio.code.*"
    "com.sublimetext.*"
    "com.sublimehq.*"
    "com.microsoft.VSCodeInsiders"
    "com.apple.dt.Xcode"
    "com.coteditor.CotEditor"
    "com.macromates.TextMate"
    "com.panic.Nova"
    "abnerworks.Typora"
    "com.uranusjr.macdown"

    # AI & LLM Tools
    "com.todesktop.*"
    "Cursor"
    "com.anthropic.claude*"
    "Claude"
    "com.openai.chat*"
    "ChatGPT"
    "com.openai.codex"
    "Codex"
    "codex-runtimes"
    "com.ollama.ollama"
    "Ollama"
    "com.lmstudio.lmstudio"
    "LM Studio"
    "co.supertool.chatbox"
    "page.jan.jan"
    "com.huggingface.huggingchat"
    "Gemini"
    "com.perplexity.Perplexity"
    "com.drawthings.DrawThings"
    "com.divamgupta.diffusionbee"
    "com.exafunction.windsurf"
    "com.quora.poe.electron"
    "chat.openai.com.*"

    # Database Clients
    "com.sequelpro.*"
    "com.sequel-ace.*"
    "com.tinyapp.*"
    "com.dbeaver.*"
    "com.navicat.*"
    "com.mongodb.compass"
    "com.redis.RedisInsight"
    "com.pgadmin.pgadmin4"
    "com.eggerapps.Sequel-Pro"
    "com.valentina-db.Valentina-Studio"
    "com.dbvis.DbVisualizer"

    # API & Network Tools
    "com.postmanlabs.mac"
    "com.konghq.insomnia"
    "com.CharlesProxy.*"
    "com.proxyman.*"
    "com.getpaw.*"
    "com.luckymarmot.Paw"
    "com.charlesproxy.charles"
    "com.telerik.Fiddler"
    "com.usebruno.app"

    # Network Proxy & VPN Tools (Clash variants - use specific patterns to avoid false positives)
    "com.clash.*"
    "ClashX*"
    "clash-*"
    "Clash-*"
    "*-clash"
    "*-Clash"
    "clash.*"
    "Clash.*"
    "clash_*"
    "*clash-verge*"
    "*Clash-Verge*"
    "clashverge*"
    "ClashVerge*"
    "com.nssurge.surge-mac"
    "*surge*"
    "*Surge*"
    "mihomo*"
    "*openvpn*"
    "*OpenVPN*"
    "net.openvpn.*"

    # Proxy Clients
    "*ShadowsocksX-NG*"
    "com.qiuyuzhou.*"
    "*v2ray*"
    "*V2Ray*"
    "*v2box*"
    "*V2Box*"
    "*nekoray*"
    "*sing-box*"
    "*OneBox*"
    "*hiddify*"
    "*Hiddify*"
    "*loon*"
    "*Loon*"
    "*quantumult*"

    # Mesh & Corporate VPNs
    "*tailscale*"
    "io.tailscale.*"
    "*zerotier*"
    "com.zerotier.*"
    "*1dot1dot1dot1*" # Cloudflare WARP
    "*cloudflare*warp*"
    "org.amnezia.*"
    "*amnezia*"
    "*Amnezia*"
    "com.wireguard.*"
    "*wireguard*"
    "*WireGuard*"

    # Commercial VPNs
    "*nordvpn*"
    "*expressvpn*"
    "*protonvpn*"
    "*surfshark*"
    "*windscribe*"
    "*mullvad*"
    "*privateinternetaccess*"

    # Screensaver & Wallpaper
    "*Aerial.saver*"
    "com.JohnCoates.Aerial*"
    "*Fliqlo*"
    "*fliqlo*"

    # Git & Version Control
    "com.github.GitHubDesktop"
    "com.sublimemerge"
    "com.torusknot.SourceTreeNotMAS"
    "com.git-tower.Tower*"
    "com.gitfox.GitFox"
    "com.github.Gitify"
    "com.fork.Fork"
    "com.axosoft.gitkraken"

    # Terminal & Shell
    "com.googlecode.iterm2"
    "net.kovidgoyal.kitty"
    "io.alacritty"
    "com.github.wez.wezterm"
    "com.hyper.Hyper"
    "com.mizage.divvy"
    "com.fig.Fig"
    "dev.warp.Warp-Stable"
    "com.termius-dmg"

    # Docker & Virtualization
    "com.docker.docker"
    "dev.orbstack.OrbStack"
    "dev.orbstack.*"
    "dev.kdrag0n.MacVirt"
    "com.utmapp.UTM"
    "com.vmware.fusion"
    "com.parallels.desktop.*"
    "org.virtualbox.app.VirtualBox"
    "com.vagrant.*"
    "com.orbstack.OrbStack"

    # System Monitoring
    "com.bjango.istatmenus*"
    "eu.exelban.Stats"
    "com.monitorcontrol.*"
    "com.bresink.system-toolkit.*"
    "com.mediaatelier.MenuMeters"
    "com.activity-indicator.app"
    "net.cindori.sensei"

    # Window Management
    "com.macitbetter.*" # BetterTouchTool, BetterSnapTool
    "com.hegenberg.*"
    "com.manytricks.*" # Moom, Witch, etc.
    "com.divisiblebyzero.*"
    "com.koingdev.*"
    "com.if.Amphetamine"
    "com.lwouis.alt-tab-macos"
    "net.matthewpalmer.Vanilla"
    "com.lightheadsw.Caffeine"
    "com.contextual.Contexts"
    "com.amethyst.Amethyst"
    "com.knollsoft.Rectangle"
    "com.knollsoft.Hookshot"
    "com.surteesstudios.Bartender"
    "com.gaosun.eul"
    "com.pointum.hazeover"

    # Launcher & Automation
    "com.runningwithcrayons.Alfred"
    "com.raycast.*"
    "com.raycast-x.*"
    "com.blacktree.Quicksilver"
    "com.stairways.keyboardmaestro.*"
    "com.manytricks.Butler"
    "com.happenapps.Quitter"
    "com.pilotmoon.scroll-reverser"
    "org.pqrs.Karabiner-Elements"
    "com.apple.Automator"

    # Note-Taking
    "com.bear-writer.*"
    "com.typora.*"
    "com.ulyssesapp.*"
    "com.literatureandlatte.*"
    "com.dayoneapp.*"
    "notion.id"
    "md.obsidian"
    "com.logseq.logseq"
    "com.evernote.Evernote"
    "com.onenote.mac"
    "com.omnigroup.OmniOutliner*"
    "net.shinyfrog.bear"
    "com.goodnotes.GoodNotes"
    "com.marginnote.MarginNote*"
    "com.roamresearch.*"
    "com.reflect.ReflectApp"
    "com.inkdrop.*"

    # Design & Creative
    "com.adobe.*"
    "com.avid.mediacomposer*"
    "com.bohemiancoding.*"
    "com.figma.*"
    "com.framerx.*"
    "com.zeplin.*"
    "com.invisionapp.*"
    "com.principle.*"
    "com.pixelmatorteam.*"
    "com.affinitydesigner.*"
    "com.affinityphoto.*"
    "com.affinitypublisher.*"
    "com.linearity.curve"
    "com.canva.CanvaDesktop"
    "com.maxon.cinema4d"
    "com.autodesk.*"
    "com.sketchup.*"
    "com.native-instruments.*"
    "com.fabfilter.*"
    "com.paceap.*"
    "com.izotope.*"
    "iZotope"
    "com.lasersoft-imaging.*"
    "app.cotypist.Cotypist"

    # Communication
    "com.tencent.xinWeChat"
    "com.tencent.qq"
    "com.alibaba.DingTalkMac"
    "com.alibaba.AliLang.osx"
    "com.alibaba.alilang3.osx.ShipIt"
    "com.alibaba.AlilangMgr.QueryNetworkInfo"
    "us.zoom.xos"
    "com.microsoft.teams*"
    "com.slack.Slack"
    "com.hnc.Discord"
    "app.legcord.Legcord"
    "org.telegram.desktop"
    "ru.keepcoder.Telegram"
    "net.whatsapp.WhatsApp"
    "com.skype.skype"
    "com.cisco.webexmeetings"
    "com.ringcentral.RingCentral"
    "com.readdle.smartemail-Mac"
    "com.airmail.*"
    "com.postbox-inc.postbox"
    "com.tinyspeck.slackmacgap"

    # Task Management
    "com.omnigroup.OmniFocus*"
    "com.culturedcode.*"
    "com.todoist.*"
    "com.any.do.*"
    "com.ticktick.*"
    "com.microsoft.to-do"
    "com.trello.trello"
    "com.asana.nativeapp"
    "com.clickup.*"
    "com.monday.desktop"
    "com.airtable.airtable"
    "com.notion.id"
    "com.linear.linear"

    # File Transfer & Sync
    "com.panic.transmit*"
    "com.binarynights.ForkLift*"
    "com.noodlesoft.Hazel"
    "com.cyberduck.Cyberduck"
    "io.filezilla.FileZilla"
    "com.apple.Xcode.CloudDocuments"
    "com.synology.*"

    # Cloud Storage & Backup
    "com.dropbox.*"
    "com.getdropbox.*"
    "*dropbox*"
    # Never a bare *Dropbox*: ~/Dropbox and Library/CloudStorage/Dropbox hold
    # the user's own projects, whose build artifacts mo purge may still remove.
    "*/Library/Logs/Dropbox*"
    "*/Library/Caches/Dropbox*"
    "*/Library/Application Support/Dropbox*"
    "*/Library/Dropbox*"
    "ws.agile.*"
    "com.backblaze.*"
    "*backblaze*"
    # Names are matched with their case, and ids are lowercase while the folders
    # these apps write under Library carry the product's spelling. Anchored to
    # those folders: a project named after a product, in CloudStorage or in
    # Xcode's DerivedData, stays purgeable.
    "*/Library/Backblaze*"
    "*/Library/Application Support/Backblaze*"
    "*/Library/Caches/Backblaze*"
    "*/Library/Logs/Backblaze*"
    "*/Library/Tailscale*"
    "*/Library/Application Support/Tailscale*"
    "*/Library/Caches/Tailscale*"
    "*/Library/Logs/Tailscale*"
    "*/Library/ZeroTier*"
    "*/Library/Application Support/ZeroTier*"
    "*/Library/Caches/ZeroTier*"
    "*/Library/Logs/ZeroTier*"
    "*/Library/NordVPN*"
    "*/Library/Application Support/NordVPN*"
    "*/Library/Caches/NordVPN*"
    "*/Library/Logs/NordVPN*"
    "*/Library/ExpressVPN*"
    "*/Library/Application Support/ExpressVPN*"
    "*/Library/Caches/ExpressVPN*"
    "*/Library/Logs/ExpressVPN*"
    "*/Library/ProtonVPN*"
    "*/Library/Application Support/ProtonVPN*"
    "*/Library/Caches/ProtonVPN*"
    "*/Library/Logs/ProtonVPN*"
    "*/Library/Surfshark*"
    "*/Library/Application Support/Surfshark*"
    "*/Library/Caches/Surfshark*"
    "*/Library/Logs/Surfshark*"
    "*/Library/Windscribe*"
    "*/Library/Application Support/Windscribe*"
    "*/Library/Caches/Windscribe*"
    "*/Library/Logs/Windscribe*"
    "*/Library/Mullvad*"
    "*/Library/Application Support/Mullvad*"
    "*/Library/Caches/Mullvad*"
    "*/Library/Logs/Mullvad*"
    "*/Library/[Nn]eko[Rr]ay*"
    "*/Library/Application Support/[Nn]eko[Rr]ay*"
    "*/Library/Caches/[Nn]eko[Rr]ay*"
    "*/Library/Logs/[Nn]eko[Rr]ay*"
    "com.box.desktop*"
    "*box.desktop*"
    "com.microsoft.OneDrive*"
    "com.microsoft.SyncReporter"
    "*OneDrive*"
    "com.google.GoogleDrive"
    "com.google.keystone*"
    "*GoogleDrive*"
    "com.amazon.drive"
    "com.apple.bird"
    "com.apple.CloudDocs*"
    "com.displaylink.*"
    "com.fujitsu.pfu.ScanSnap*"
    "com.citrix.*"
    "org.xquartz.*"
    "us.zoom.updater*"
    "com.DigiDNA.iMazing*"
    "com.shirtpocket.*"
    "homebrew.mxcl.*"
    "sh.brew.*"

    # Remote Desktop / Remote Access
    "org.chromium.chromoting*"
    "com.google.chrome_remote_desktop*"
    "com.teamviewer.*"
    "com.realvnc.*"
    "com.logmein.*"
    "com.anydesk.*"

    # Screenshot & Recording
    "com.cleanshot.*"
    "com.xnipapp.xnip"
    "com.reincubate.camo"
    "com.tunabellysoftware.ScreenFloat"
    "net.telestream.screenflow*"
    "com.techsmith.snagit*"
    "com.techsmith.camtasia*"
    "com.obsidianapp.screenrecorder"
    "com.kap.Kap"
    "com.getkap.*"
    "com.linebreak.CloudApp"
    "com.droplr.droplr-mac"

    # Media & Entertainment
    "com.spotify.client"
    "com.apple.Music"
    "com.apple.podcasts"
    "com.apple.BKAgentService"
    "com.apple.iBooksX"
    "com.apple.iBooks"
    "com.blackmagic-design.*"
    "com.colliderli.iina"
    "org.videolan.vlc"
    "io.mpv"
    "tv.plex.player.desktop"
    "com.netease.163music"

    # Web Browsers
    "Firefox"
    "org.mozilla.*"

    # Scientific & Professional Software
    "com.crowdstrike.*"
    "com.kolide.*"
    "com.sas.*"
    "com.mathworks.*"
    "com.ibm.spss.*"
    "com.wolfram.*"
    "com.stata.*"
    "org.rstudio.*"
    "com.tableausoftware.*"

    # License & App Stores
    "com.paddle.Paddle*"
    "com.quicken.*"
    "com.setapp.DesktopClient"
    "com.devmate.*"
    "org.sparkle-project.Sparkle*"
)

# WebKit names per-app Darwin directories <helper>+<bundle id>. Discovery
# and data review must agree on the helpers, never the shared service roots.
# In Bash 3.2, readonly NAME=(...) is local when sourced inside a function.
UNINSTALL_WEBKIT_HELPERS=(
    com.apple.WebKit.GPU
    com.apple.WebKit.Networking
    com.apple.WebKit.WebContent
)
readonly UNINSTALL_WEBKIT_HELPERS

# Generic app-name words that collide with many unrelated LaunchAgents/Daemons.
# find_app_files uses these to prioritize user LaunchAgents. System job review
# applies the case-insensitive guard in _mole_uninstall_is_common_app_name.
readonly LAUNCH_AGENT_NAME_COMMON_WORDS="Music|Notes|Photos|Finder|Safari|Preview|Calendar|Contacts|Messages|Reminders|Clock|Weather|Stocks|Books|News|Podcasts|Voice|Files|Store|System|Helper|Agent|Daemon|Service|Update|Sync|Backup|Cloud|Manager|Monitor|Server|Client|Worker|Runner|Launcher|Driver|Plugin|Extension|Widget|Utility"
