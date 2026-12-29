import Foundation
import LocalAuthentication

enum WhatsNewPlatform: Hashable, Sendable {
    case iOS
    case macOS

    static var current: WhatsNewPlatform {
        #if os(macOS)
        .macOS
        #else
        .iOS
        #endif
    }
}

struct WhatsNewFeatureLink: Sendable {
    let title: LocalizedStringResource
    let url: URL
}

struct WhatsNewFeature: Identifiable, Sendable {
    let id: String
    let title: LocalizedStringResource
    let detail: LocalizedStringResource
    let systemImage: String
    let platforms: Set<WhatsNewPlatform>
    let links: [WhatsNewFeatureLink]

    init(
        id: String,
        title: LocalizedStringResource,
        detail: LocalizedStringResource,
        systemImage: String,
        platforms: Set<WhatsNewPlatform> = [.iOS, .macOS],
        links: [WhatsNewFeatureLink] = []
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.platforms = platforms
        self.links = links
    }
}

struct WhatsNewRelease: Identifiable, Sendable {
    let version: String
    let features: [WhatsNewFeature]

    var id: String { version }
}

/// User-facing release highlights, filtered for the current platform.
enum WhatsNewCatalog {
    static func release(
        version: String,
        platform: WhatsNewPlatform,
        deviceHasTouchID: Bool = deviceHasTouchID
    ) -> WhatsNewRelease? {
        let features: [WhatsNewFeature]

        switch version {
        case "1.24.0":
            features = [
                WhatsNewFeature(
                    id: "browser-extension",
                    title: "Fill passwords in Chrome and Firefox",
                    detail: "Add the KeeForge extension to Chrome or Firefox to fill your logins in one click, create a strong password when you sign up, and save new logins to KeeForge. Turn it on in Settings → Browsers.",
                    systemImage: "puzzlepiece.extension",
                    platforms: [.macOS],
                    links: [
                        URL(string: "https://chromewebstore.google.com/detail/jlnelpagadpmiinbcoiiakneicmdplda").map {
                            WhatsNewFeatureLink(title: "Get the extension for Chrome", url: $0)
                        },
                        URL(string: "https://addons.mozilla.org/firefox/addon/keeforge/").map {
                            WhatsNewFeatureLink(title: "Get the extension for Firefox", url: $0)
                        },
                    ].compactMap { $0 }
                ),
                WhatsNewFeature(
                    id: "passkey-exchange-ios",
                    title: "Bring your passkeys with you",
                    detail: "Switching password managers? Move your passkeys into KeeForge, or out to another app, without setting each one up again. Moving them in needs iOS 26.4 or later.",
                    systemImage: "person.badge.key",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "passkey-exchange-mac",
                    title: "Bring your passkeys with you",
                    detail: "Switching password managers? Move your passkeys into KeeForge, or out to another app, without setting each one up again. Moving them in needs macOS 26.4 or later.",
                    systemImage: "person.badge.key",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "entry-templates",
                    title: "Keep cards and IDs organized",
                    detail: "Save a credit card, bank account, ID or private note with the right fields already set up, and card numbers and PINs hidden until you need them.",
                    systemImage: "creditcard",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "faster-and-smoother",
                    title: "Faster and smoother",
                    detail: "Large databases open and save much faster, and changes to cloud databases save right away while they upload in the background.",
                    systemImage: "bolt"
                ),
            ]
        case "1.23.0":
            features = [
                WhatsNewFeature(
                    id: "mac-redesign",
                    title: "KeeForge for Mac, redesigned",
                    detail: "KeeForge for Mac is rebuilt from the ground up as a native Mac app. Find it on the Mac App Store or download it from GitHub.",
                    systemImage: "macbook",
                    platforms: [.iOS],
                    links: URL(string: "https://github.com/KeeForge/KeeForge/releases/latest").map {
                        [WhatsNewFeatureLink(title: "Download the latest release", url: $0)]
                    } ?? []
                ),
                WhatsNewFeature(
                    id: "mac-native-app",
                    title: "A new KeeForge for Mac",
                    detail: "KeeForge is rebuilt as a native Mac app. Each database window shows the sidebar, your entries, and the selected entry side by side, and you edit an entry right where you read it.",
                    systemImage: "macwindow",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "mac-multiple-databases",
                    title: "Open several databases at once",
                    detail: "Each database opens in its own window, and closing a window locks only that database. Choose Window → Databases to open, add, or create another.",
                    systemImage: "macwindow.on.rectangle",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "entry-row-menu",
                    title: "More when you touch and hold",
                    detail: "Touch and hold an entry in any list to copy its verification code or change its icon.",
                    systemImage: "hand.tap",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "recycle-bin-origin",
                    title: "A clearer Recycle Bin",
                    detail: "The Recycle Bin shows which group each item came from and when it was deleted. Touch and hold an item to restore it, or choose Restore to Group… to put it somewhere else.",
                    systemImage: "trash",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "autofill-unlock-sheet",
                    title: "Unlock AutoFill in one place",
                    detail: deviceHasTouchID
                        ? "AutoFill now unlocks in a sheet that names the database, with your master password and Touch ID together."
                        : "AutoFill now unlocks in a sheet that names the database, with your master password and Face ID together.",
                    systemImage: "lock.open",
                    platforms: [.iOS]
                ),
            ]
        case "1.22.0":
            features = [
                WhatsNewFeature(
                    id: "ios-new-look",
                    title: "A new look for iPhone and iPad",
                    detail: "KeeForge has a refreshed design. A database opens on an overview of all entries, verification codes, tags, and groups, and entry details, the editor, and unlocking are cleaner throughout.",
                    systemImage: "sparkles",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "totp-text-menu",
                    title: "Insert verification codes anywhere",
                    detail: "When an app doesn't offer your verification code, tap the field, choose AutoFill, then Passwords, and pick the entry in KeeForge to insert its code.",
                    systemImage: "text.cursor",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "iphone-duo",
                    title: "Ready for iPhone Duo",
                    detail: "Open the phone and KeeForge switches to a side-by-side layout; close it and it switches back. Your place, your search, and any unsaved edits stay as they were.",
                    systemImage: "rectangle.split.2x1",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "create-key-file",
                    title: "Create a key file in KeeForge",
                    detail: "Make a new key file while you create a database or change its master key. Keep a copy somewhere safe: without it, the database can't be opened.",
                    systemImage: "key"
                ),
            ]
        case "1.21.0":
            features = [
                WhatsNewFeature(
                    id: "mac-ssh-agent",
                    title: "Use your SSH keys from KeeForge",
                    detail: "Turn on Settings → SSH Agent so `ssh`, `git`, and other tools can use the SSH keys in your unlocked database. Keys stop working as soon as the database locks, and none are written to disk.",
                    systemImage: "terminal",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "generate-passphrases",
                    title: "Generate passphrases",
                    detail: "Create passwords made of random words, and choose how many words and the separator between them. AutoFill uses the same settings.",
                    systemImage: "text.word.spacing"
                ),
                WhatsNewFeature(
                    id: "share-database",
                    title: "Share your database",
                    detail: "Export Copy is now Share. Save a copy to Files, send it with AirDrop, or open it in another KeePass app.",
                    systemImage: "square.and.arrow.up",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "faster-biometric-unlock",
                    title: "Unlock faster with Face ID and Touch ID",
                    detail: "When a database hasn't changed since you last opened it, Face ID, Touch ID, and Apple Watch unlock it much faster, in the app and in AutoFill.",
                    systemImage: "bolt",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "faster-biometric-unlock-mac",
                    title: "Unlock faster with Touch ID",
                    detail: "When a database hasn't changed since you last opened it, Touch ID and Apple Watch unlock it much faster, in the app and in AutoFill.",
                    systemImage: "bolt",
                    platforms: [.macOS]
                ),
            ]
        case "1.20.0":
            features = [
                WhatsNewFeature(
                    id: "restore-recycle-bin",
                    title: "Restore from the Recycle Bin",
                    detail: "Choose Restore on an entry or group in the Recycle Bin to bring it back. It returns to the group it came from when KeeForge knows it; otherwise, pick where it goes.",
                    systemImage: "arrow.uturn.backward"
                ),
                WhatsNewFeature(
                    id: "arrange-protect-custom-fields",
                    title: "Arrange and protect custom fields",
                    detail: "Reorder custom fields while editing an entry, and protect sensitive ones so they stay hidden until you reveal them.",
                    systemImage: "list.bullet.rectangle"
                ),
                WhatsNewFeature(
                    id: "manage-custom-icons",
                    title: "Manage your custom icons",
                    detail: "Rename or delete a database's custom icons from Database Details or the icon picker. Anything that used a deleted icon goes back to its default.",
                    systemImage: "photo.on.rectangle",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "mac-touch-id-auto-unlock",
                    title: "Unlock automatically with Touch ID",
                    detail: "Turn on Auto-Unlock with Touch ID in Settings to get a Touch ID prompt as soon as you open a database or return to its locked window. It applies to AutoFill too.",
                    systemImage: "touchid",
                    platforms: [.macOS]
                ),
            ]
        case "1.19.0":
            features = [
                WhatsNewFeature(
                    id: "entry-additional-urls",
                    title: "Add more URLs to an entry",
                    detail: "Add every address a login is used on while editing an entry. AutoFill matches each one, and KeePassXC and KeePass2Android read them too.",
                    systemImage: "link"
                ),
                WhatsNewFeature(
                    id: "move-several-entries",
                    title: "Move several entries at once",
                    detail: "Touch and hold an entry, choose Select Entries, and pick the others, even from other groups or search results. Then move them to a group together.",
                    systemImage: "checklist",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "move-several-entries-mac",
                    title: "Move several entries at once",
                    detail: "Right-click an entry, choose Select Entries, and pick the others, even from other groups or search results. Then move them to a group together.",
                    systemImage: "checklist",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "russian-localization",
                    title: "Use KeeForge in Russian",
                    detail: "KeeForge and AutoFill are now fully translated into Russian.",
                    systemImage: "globe"
                ),
            ]
        case "1.18.0":
            features = [
                WhatsNewFeature(
                    id: "prevent-database-corruption",
                    title: "Update entry notes safely",
                    detail: "Updating KeeForge prevents new corruption when saving entry notes but does not repair already damaged files. Restore a readable backup or create a recovered copy with the offline tool.",
                    systemImage: "checkmark.shield",
                    links: URL(string: "https://github.com/KeeForge/kdbx-recovery").map {
                        [WhatsNewFeatureLink(title: "KeeForge KDBX recovery tool", url: $0)]
                    } ?? []
                ),
                WhatsNewFeature(
                    id: "import-apple-passwords",
                    title: "Bring your Apple passwords into KeeForge",
                    detail: "Import passwords, notes, and verification codes from Apple’s Passwords app. Preview the import before adding entries.",
                    systemImage: "square.and.arrow.down"
                ),
                WhatsNewFeature(
                    id: "entry-editor-upgrades",
                    title: "Do more in the entry editor",
                    detail: "Manage attachments, set expiration dates, and preview verification codes before saving.",
                    systemImage: "square.and.pencil"
                ),
                WhatsNewFeature(
                    id: "cloud-sync-when-ready",
                    title: "Open cloud databases without waiting",
                    detail: "Open the copy on your device right away, then sync when ready. Saving still checks for cloud conflicts.",
                    systemImage: "icloud"
                ),
                WhatsNewFeature(
                    id: "authentication-grace-period",
                    title: "Choose when to authenticate again",
                    detail: "Choose when KeeForge asks again to reveal or copy protected fields. Locking always ends the grace period.",
                    systemImage: "lock.shield"
                ),
                WhatsNewFeature(
                    id: "database-view-menu",
                    title: "Find entries and verification codes your way",
                    detail: "Switch between entries, groups, verification codes, tags, and the Recycle Bin from the database view menu.",
                    systemImage: "list.bullet.rectangle",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "mac-menu-bar-search",
                    title: "Search from the Mac menu bar",
                    detail: "Search your unlocked database from any app with an optional shortcut. Copy credentials or open entries in KeeForge.",
                    systemImage: "magnifyingglass",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "mac-apple-watch-unlock",
                    title: "Unlock with Touch ID or Apple Watch",
                    detail: "Unlock the Mac app with Touch ID or Apple Watch after one master-password unlock. AutoFill uses Touch ID only.",
                    systemImage: "applewatch",
                    platforms: [.macOS]
                ),
            ]
        case "1.17.0":
            features = [
                WhatsNewFeature(
                    id: "ftp-databases",
                    title: "Connect to databases over FTP",
                    detail: "Open, save, and create databases on an FTP server. FTP is unencrypted, so use it only on a network you trust.",
                    systemImage: "network"
                ),
                WhatsNewFeature(
                    id: "yubikey-unlock",
                    title: "Unlock with a YubiKey — experimental",
                    detail: "Use a YubiKey over NFC on a supported iPhone to open protected KDBX 4 databases read-only.",
                    systemImage: "key.horizontal",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "edit-custom-fields",
                    title: "Edit custom fields",
                    detail: "Add, rename, edit, and remove custom fields. Protected fields stay hidden and remain protected after renaming.",
                    systemImage: "list.bullet.rectangle"
                ),
                WhatsNewFeature(
                    id: "autofill-save-group",
                    title: "Choose where AutoFill saves new entries",
                    detail: "Choose the group where each database saves new AutoFill passwords and passkeys. The save screen shows which group will be used.",
                    systemImage: "folder"
                ),
                WhatsNewFeature(
                    id: "japanese-localization",
                    title: "Use KeeForge in Japanese",
                    detail: "KeeForge and AutoFill are now fully translated into Japanese.",
                    systemImage: "globe"
                ),
            ]
        case "1.16.0":
            features = [
                WhatsNewFeature(
                    id: "native-mac-app",
                    title: "KeeForge is now on Mac",
                    detail: "Find KeeForge on the Mac App Store. The native Mac app runs on macOS 15 or later, with AutoFill and your local and WebDAV databases.",
                    systemImage: "macbook",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "native-mac-app-mac",
                    title: "KeeForge is now on Mac",
                    detail: "This is the new native Mac app, with AutoFill and your local and WebDAV databases.",
                    systemImage: "macbook",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "duplicate-entry",
                    title: "Duplicate an entry",
                    detail: "Touch and hold an entry and choose Duplicate to start a new entry already filled in from it.",
                    systemImage: "plus.square.on.square",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "duplicate-entry-mac",
                    title: "Duplicate an entry",
                    detail: "Right-click an entry and choose Duplicate to start a new entry already filled in from it.",
                    systemImage: "plus.square.on.square",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "copy-from-list",
                    title: "Copy without opening an entry",
                    detail: "Touch and hold an entry in the list to copy its username or password. Copying a password still asks for Face ID, Touch ID, or your passcode.",
                    systemImage: "doc.on.doc",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "copy-from-list-mac",
                    title: "Copy without opening an entry",
                    detail: "Right-click an entry in the list to copy its username or password. Copying a password still asks you to confirm it’s you.",
                    systemImage: "doc.on.doc",
                    platforms: [.macOS]
                ),
            ]
        case "1.15.0":
            features = [
                WhatsNewFeature(
                    id: "merge-changes",
                    title: "Merge changes instead of choosing",
                    detail: "When another device changed your database while you were editing, the save prompt now offers Merge Changes. Both sets of edits are combined the way KeePass and KeePassXC do, so neither has to be thrown away.",
                    systemImage: "arrow.triangle.merge"
                ),
                WhatsNewFeature(
                    id: "move-to-group",
                    title: "Move entries and groups",
                    detail: "Entries and groups now offer a Move to Group action that files them somewhere else. Moves travel with your database, so your other devices and other KeePass apps see them too.",
                    systemImage: "folder"
                ),
                WhatsNewFeature(
                    id: "database-encryption-options",
                    title: "Choose your encryption",
                    detail: "A new Advanced section in the New Database form lets you pick AES-256 or ChaCha20, and how much work it takes to unlock — Balanced, Strong, or Maximum. The default is unchanged.",
                    systemImage: "lock.shield"
                ),
            ]
        case "1.14.0":
            features = [
                WhatsNewFeature(
                    id: "change-master-key",
                    title: "Change your master password",
                    detail: "Set a new master password, or add, replace, or remove a key file, right from Database Details. A backup under the old key is kept, and biometric unlock keeps working.",
                    systemImage: "lock.rotation"
                ),
                WhatsNewFeature(
                    id: "totp-enrollment",
                    title: "Set up verification codes",
                    detail: "Scan a QR code, paste a setup link, or type a key to add a verification code while editing an entry. Codes are saved in your database, so they work in other KeePass apps too.",
                    systemImage: "qrcode.viewfinder",
                    platforms: [.iOS]
                ),
                // Same feature, minus the camera: `TOTPQRScannerSheet` is
                // iOS-only, so the Mac wording cannot promise QR scanning.
                WhatsNewFeature(
                    id: "totp-enrollment-mac",
                    title: "Set up verification codes",
                    detail: "Paste a setup link or type a key to add a verification code while editing an entry. Codes are saved in your database, so they work in other KeePass apps too.",
                    systemImage: "timer",
                    platforms: [.macOS]
                ),
                WhatsNewFeature(
                    id: "chinese-localization",
                    title: "Use KeeForge in Chinese",
                    detail: "KeeForge is now fully translated into Simplified and Traditional Chinese throughout the app and AutoFill.",
                    systemImage: "globe"
                ),
            ]
        case "1.13.1":
            features = [
                WhatsNewFeature(
                    id: "export-copy",
                    title: "Export a copy of your database",
                    detail: "Databases now offer Export Copy… — from the database list and from Database Details — to save a copy under a timestamped name. Handy for merging changes with another KeePass app when a cloud upload is stuck.",
                    systemImage: "square.and.arrow.up"
                ),
                WhatsNewFeature(
                    id: "device-backups",
                    title: "Reach your on-device backups",
                    detail: "Database Details now lists the last five backups KeeForge made on this device before saving or replacing a database, and each one can be exported.",
                    systemImage: "clock.arrow.circlepath"
                ),
            ]
        case "1.13.0":
            features = [
                WhatsNewFeature(
                    id: "file-sharing",
                    title: "Copy databases from your computer",
                    detail: "KeeForge's Documents folder now appears in Finder and Windows File Sharing. Drop a .kdbx file there and it joins your database list automatically.",
                    systemImage: "folder.badge.plus",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "entry-icons",
                    title: "Give your entries their own icons",
                    detail: "Choose an entry's icon from the KeePass icon set or your database's custom icons — or download the website's own icon. Your choice is saved in the database, so it shows up everywhere. Thanks to @miquno.",
                    systemImage: "paintpalette"
                ),
                WhatsNewFeature(
                    id: "autofill-create-credential",
                    title: "Create credentials right from AutoFill",
                    detail: "Signing up somewhere new? The AutoFill picker's + button starts a new entry pre-filled with the site and a generated password, and fills it as soon as you save. Thanks to @miquno.",
                    systemImage: "person.badge.plus",
                    platforms: [.iOS]
                ),
            ]
        case "1.12.0":
            features = [
                WhatsNewFeature(
                    id: "group-editor",
                    title: "Edit groups in one place",
                    detail: "Rename a group, organize it with tags, choose an icon, add notes, and control whether its entries appear in Search and AutoFill.",
                    systemImage: "square.and.pencil"
                ),
                WhatsNewFeature(
                    id: "passkey-registration",
                    title: "Save new passkeys with KeeForge",
                    detail: "Choose KeeForge when an app or website offers to add a passkey, and save it directly to your default AutoFill database.",
                    systemImage: "person.badge.key",
                    platforms: [.iOS]
                ),
                WhatsNewFeature(
                    id: "entry-folder-context",
                    title: "See where every entry belongs",
                    detail: "Search results and the tag browser now show the folder each entry lives in, so similarly named entries are easier to tell apart.",
                    systemImage: "folder"
                ),
                WhatsNewFeature(
                    id: "french-spanish-localization",
                    title: "Use KeeForge in French or Spanish",
                    detail: "KeeForge is now fully translated into French and Spanish throughout the app and AutoFill.",
                    systemImage: "globe"
                ),
            ]
        case "1.11.0":
            features = [
                WhatsNewFeature(
                    id: "entry-history",
                    title: "See and restore earlier versions",
                    detail: "Browse the earlier versions of an entry and restore one. The current contents are kept, so you can undo it. Thanks to @miquno.",
                    systemImage: "clock.arrow.circlepath"
                ),
                WhatsNewFeature(
                    id: "tag-browser",
                    title: "Browse your entries by tag",
                    detail: "Find entries by the tags you already use, including tags inherited from their group. Search by tag, and pick from suggestions while editing.",
                    systemImage: "tag"
                ),
                WhatsNewFeature(
                    id: "autofill-possible-matches",
                    title: "Clearer AutoFill suggestions",
                    detail: "Exact matches for a site are listed apart from possible matches on related subdomains. A possible match is never filled unless you pick it. Thanks to @ftorga.",
                    systemImage: "checkmark.shield"
                ),
                WhatsNewFeature(
                    id: "group-icons",
                    title: "Give your groups their own icons",
                    detail: "Choose from the standard KeePass icon set so your groups are recognizable at a glance. Thanks to @miquno.",
                    systemImage: "paintpalette"
                ),
            ]
        case "1.10.4":
            features = [
                WhatsNewFeature(
                    id: "autofill-all-databases",
                    title: "AutoFill from all your databases",
                    detail: "Get suggestions from every database at once, choose which ones AutoFill uses, and switch databases without leaving the AutoFill panel.",
                    systemImage: "rectangle.stack"
                ),
                WhatsNewFeature(
                    id: "autofill-hidden-groups",
                    title: "Hide groups from AutoFill",
                    detail: "Hide a group and its entries stop appearing when you fill passwords, while staying fully visible when you browse the database in the app.",
                    systemImage: "eye.slash"
                ),
                WhatsNewFeature(
                    id: "community-contributors",
                    title: "Built with the community",
                    detail: "Thanks to @miquno and @ftorga, whose open-source contributions helped shape this release.",
                    systemImage: "heart"
                ),
            ]
        case "1.10.3":
            features = [
                WhatsNewFeature(
                    id: "database-file-details",
                    title: "View database details",
                    detail: "See your database's format, file size, last update, encryption, key-derivation settings, and compression without unlocking it.",
                    systemImage: "doc.text"
                ),
                WhatsNewFeature(
                    id: "reliability-improvements",
                    title: "A more reliable KeeForge",
                    detail: "This update includes a broad set of fixes and refinements across unlocking, search, AutoFill, cloud sync, WebDAV, passkeys, one-time codes, and more.",
                    systemImage: "checkmark.circle",
                    platforms: [.iOS]
                ),
            ]
        case "1.10.2":
            features = [
                WhatsNewFeature(
                    id: "feedback-options",
                    title: "Send richer feedback",
                    detail: "Attach a photo when it helps explain an issue, and optionally add an email address if you'd like a reply.",
                    systemImage: "photo"
                ),
                WhatsNewFeature(
                    id: "german-localization",
                    title: "Use KeeForge in German",
                    detail: "KeeForge is now fully translated into German throughout the app and AutoFill.",
                    systemImage: "globe"
                ),
                WhatsNewFeature(
                    id: "keeotp-codes",
                    title: "Use KeeOTP verification codes",
                    detail: "KeeForge now recognizes one-time passwords saved by the KeeOTP and KeeOtp2 plugins, so you can use their verification codes normally.",
                    systemImage: "timer"
                ),
            ]
        case "1.10.1":
            features = [
                WhatsNewFeature(
                    id: "database-compatibility",
                    title: "Open more KeePass databases",
                    detail: "KeeForge can now open older KeePass 3.1 vaults and databases protected with Twofish — and keeps their original encryption when you save.",
                    systemImage: "lock.doc"
                ),
                WhatsNewFeature(
                    id: "local-webdav",
                    title: "Connect to local WebDAV servers",
                    detail: "Use KeeForge with a trusted local WebDAV server even when it doesn't support HTTPS. The option lives under Advanced and includes a clear security warning.",
                    systemImage: "network"
                ),
                WhatsNewFeature(
                    id: "autofill-setup",
                    title: "Set up AutoFill more easily",
                    detail: "If AutoFill is off, KeeForge now lets you know and helps you turn it on right from your database list or Settings.",
                    systemImage: "text.cursor",
                    platforms: [.iOS]
                ),
            ]
        default:
            return nil
        }

        let supportedFeatures = features.filter { $0.platforms.contains(platform) }
        guard supportedFeatures.isEmpty == false else { return nil }

        return WhatsNewRelease(version: version, features: supportedFeatures)
    }

    // `biometryType` is set by the evaluation even when nothing is enrolled.
    private static var deviceHasTouchID: Bool {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType == .touchID
    }
}

@MainActor
struct WhatsNewPresentationHistory {
    private static let presentedVersionsKey = "KeeForge.whatsNew.presentedVersions"

    let defaults: UserDefaults

    func claimPresentation(for version: String) -> Bool {
        var presentedVersions = Set(
            defaults.stringArray(forKey: Self.presentedVersionsKey) ?? []
        )
        guard presentedVersions.insert(version).inserted else {
            return false
        }

        defaults.set(presentedVersions.sorted(), forKey: Self.presentedVersionsKey)
        return true
    }
}

@MainActor
enum WhatsNewPresentationService {

    /// Returns and claims the current release, ensuring it is presented at
    /// most once on this device. A version with no feature catalog is skipped.
    static func releaseToPresent(
        currentVersion: String? = uiTestingVersion ?? Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String,
        platform: WhatsNewPlatform = .current,
        defaults: UserDefaults = .standard,
        isEnabled: Bool = SettingsService.showWhatsNewAfterUpdates,
        uiTestingPresentationOverride: Bool? = uiTestingPresentationOverride
    ) -> WhatsNewRelease? {
        if uiTestingPresentationOverride == false {
            return nil
        }

        guard let currentVersion,
              let release = WhatsNewCatalog.release(
                  version: currentVersion,
                  platform: platform
              ) else {
            return nil
        }

        // Opted-in UI tests need deterministic presentation even when the
        // simulator's defaults survived a previous test run.
        if uiTestingPresentationOverride == true {
            return release
        }

        // Turned off, the version stays unclaimed: nothing was shown.
        guard isEnabled else { return nil }

        let history = WhatsNewPresentationHistory(defaults: defaults)
        guard history.claimPresentation(for: currentVersion) else {
            return nil
        }
        return release
    }

    private static var uiTestingPresentationOverride: Bool? {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        guard processInfo.arguments.contains("-ui-testing") else { return nil }
        return processInfo.environment["UI_TEST_SHOW_WHATS_NEW"] == "1" || uiTestingVersion != nil
        #else
        return nil
        #endif
    }

    /// Most patch releases have no sheet by design, so a UI test can name a version that has one.
    private static var uiTestingVersion: String? {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        guard processInfo.arguments.contains("-ui-testing"),
              let value = processInfo.environment["UI_TEST_SHOW_WHATS_NEW"], value.contains(".") else { return nil }
        return value
        #else
        return nil
        #endif
    }
}
