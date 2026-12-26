# SideHub

One iPhone app that combines **LiveContainer**, **SideStore** (AltStore lineage) and **StikDebug**:

- **Unlimited apps, one app ID.** Apps run *inside* SideHub (LiveContainer), so a free Apple ID's 3-app limit doesn't apply. Each app's code (`Documents/Applications`) and saves (`Documents/Data`) live in SideHub's own folder on the iPhone.
- **Tap to launch with JIT.** StikDebug's engine is built in (`App/SideHubJIT`). With "Launch with JIT" on (the default for new apps), SideHub starts the app in its own process and attaches the debugger to it, with no second app. Home-screen links (long-press ▸ *Copy Home Screen link*, used in a Shortcuts "Open URL" icon) go through the same path.
- **Stays signed.** Built-in SideStore signs with your Apple ID and refreshes SideHub on-device; Siri / Shortcuts *Refresh All Apps*; expiry countdown + notifications; and **SideHub Helper** on your Mac (menu bar, opens at login) that warns you and reinstalls SideHub over USB/Wi-Fi before it expires, keeping all apps and saves.
- **Simple UI.** First launch walks through: Apple ID → VPN + pairing file → Mac helper → auto-refresh. Then it's a grid of apps: tap to open, long-press for JIT toggle, backup/restore saves, settings. Everything LiveContainer and SideStore offer is still under Settings, Sources and the list view.

## Install (Xcode, free Apple ID)

```bash
./scripts/setup.sh
```

The script finds your Team ID, builds SideStore, installs SideHub Helper, and opens the project. In Xcode pick scheme **LiveContainer** (that's SideHub) and your iPhone, then press **Run**. The helper's *Install SideHub on iPhone* does the same build and install for you.

On the iPhone the first time: *Settings ▸ General ▸ VPN & Device Management* ▸ trust your Apple ID, and turn on *Settings ▸ Privacy & Security ▸ Developer Mode*.

### Or install the IPA

Each [release](https://github.com/A-Hackers-Guide/SideHub/releases) has an unsigned `SideHub.ipa` (bundle ID `com.sidehub.app`). Install it with SideStore or AltStore, which sign it for your Apple ID. It's a separate app from an Xcode-built SideHub (`com.sidehub.app.<TEAM>`), so it won't see the apps you installed in that one.

## Updating apps inside SideHub

An app running in SideHub can update itself by opening `sidehub://install?url=<link to its IPA>`. SideHub downloads it and, when the bundle ID matches the app that asked, replaces it without prompting (data kept) and reopens it. Install links from anywhere else, such as Safari, still ask *Replace* or *Install as new*.

## Setup on the iPhone

1. **Apple ID.** *Open SideStore*, sign in, tap *Refresh All* once, then *Import certificate*. Your password goes to Apple through SideStore; SideHub doesn't store it. Required on iOS 26+, where apps inside SideHub must be signed.
2. **VPN + pairing file.** Install **LocalDevVPN** from the App Store and turn it on. Pairing file:
   - **iOS 27+:** tap *Pair this iPhone*, then in *Settings ▸ Privacy & Security ▸ Developer Mode* tap *Pair with SideHub*.
   - **Older iOS:** make one with [iloader](https://iloader.app) on a computer and send it with SideHub Helper (*Send Pairing File to iPhone…*), or pick the file in setup.
3. **Mac helper** (optional) and **auto-refresh.** Turn on expiry alerts. Add a daily Shortcuts automation that runs *Refresh All Apps*.

## How it's built

| Path | What |
|---|---|
| `App/` | Fork of LiveContainer (the host). SideHub code: `App/LiveContainerSwiftUI/SideHub/` |
| `App/SideHubJIT/` | Swift package: StikDebug's engine (`StikDebug/`), its prebuilt `idevice` library, and `SideHubFacade.swift` (the API SideHub calls) |
| `scripts/embed_sidestore.sh` | Xcode build phase: embeds SideStore as LiveContainer's built-in guest, plus Siri intents and the JIT scripts |
| `scripts/build_sidestore.sh` | Builds LiveContainer's SideStore fork from `upstream/SideStore-LC` |
| `scripts/patch_project.py` | Re-applies SideHub's Xcode project changes (safe to rerun) |
| `scripts/sync_upstream.sh` | Fetches upstream (`--pinned` = exact commits in `upstream.lock`) |
| `Mac/SideHubHelper/` | The menu bar helper (`scripts/build_mac_helper.sh`) |
| `tools/dylibify/` | MIT tool that turns SideStore's executable into a loadable library |

**Updating upstream:** run `scripts/sync_upstream.sh`. Then re-copy LiveContainer into `App/` (or merge it), run `scripts/patch_project.py`, then `scripts/build_sidestore.sh`, and rebuild. Your apps and saves stay because the bundle ID never changes.

## Honest limits

- **JIT on iOS 26+ with Apple's TXM** (iPhone XS-era and newer on 26; nearly everything on 27): Apple only lets apps get JIT if they cooperate through StikDebug's script protocol. That covers emulators like UTM, DolphiniOS, MeloNX, Geode and others listed in `AutoScriptAssignments.swift`, plus any per-app script you set. Ordinary apps don't need JIT and run normally. If JIT can't be enabled, the app still opens and SideHub tells you why.
- **VPN app needed.** A free Apple ID can't ship its own VPN extension, so LocalDevVPN is required for JIT and on-device refresh.
- **Not supported inside SideHub:** app extensions (widgets, keyboards) and remote push notifications. Some apps are incompatible; see [LiveContainer's compatibility list](https://github.com/LiveContainer/LiveContainer/labels/compatibility).
- **HealthKit entitlements are removed** because free Apple IDs can't sign them. If Xcode rejects *Increased Memory Limit* for your account, delete that key from `App/entitlements.xml`.
- **Two signers.** The Mac helper's reinstall signs with Xcode's certificate, while SideStore uses its own. Both keep your data. If apps inside stop launching after switching, re-import the certificate in setup step 1.

## License

AGPL-3.0, like LiveContainer, SideStore, AltStore and StikDebug, whose code this is built from. `tools/dylibify` is MIT.
