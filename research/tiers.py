#!/usr/bin/env python3
"""Write the first candidate profile for iOS 27.2 from judgement about each running job.
Everything here is a *candidate*: `leansim trim search` decides what survives."""
import json, sys

KEEP = {  # never disable: the Home Screen, app lifecycle, AXe, simctl features, widgets
 "com.apple.SpringBoard": "the Home Screen",
 "com.apple.backboardd": "display and touch",
 "com.apple.runningboardd": "app lifecycle",
 "com.apple.logd": "logging; `leansim logs` reads it", "com.apple.syslogd": "logging", "com.apple.diagnosticd": "log streaming",
 "com.apple.notifyd": "core IPC", "com.apple.configd_sim": "network config", "com.apple.lsd": "LaunchServices",
 "com.apple.mobile.installd": "simctl install", "com.apple.installcoordinationd": "simctl install",
 "com.apple.containermanagerd": "app containers", "com.apple.containermanagerd.system": "app containers",
 "com.apple.tccd": "permissions; simctl privacy", "com.apple.securityd": "keychain", "com.apple.trustd": "TLS",
 "com.apple.pluginkit.pkd": "extensions, widgets", "com.apple.fontservicesd": "fonts", "com.apple.FileCoordination": "file coordination",
 "com.apple.iconservices.iconservicesagent": "Home Screen icons", "com.apple.chronod": "WidgetKit timelines",
 "com.apple.liveactivitiesd": "Live Activities", "com.apple.linkd": "App Intents: widget configuration, shortcuts",
 "com.apple.usernotificationsd": "notifications; simctl push", "com.apple.apsd": "push",
 "com.apple.pasteboard.pasted": "copy and paste", "com.apple.swcd": "universal links", "com.apple.nsurlsessiond": "background URLSession",
 "com.apple.nsurlsessiond.sync": "background URLSession", "com.apple.locationd": "simctl location",
 "com.apple.mediaremoted": "audio sessions", "com.apple.dasd": "BGTaskScheduler", "com.apple.revisiond": "document versions",
 "com.apple.countryd": "region", "com.apple.systemstatusd": "status bar", "com.apple.localizationswitcherd": "language changes",
 "com.apple.managedconfiguration.profiled": "SpringBoard asks it about restrictions constantly",
 "com.apple.purplebuddy.budd": "setup assistant; off may re-run setup", "com.apple.mobileassetd": "asset catalog, fonts, keyboards",
 "com.apple.accessibility.axassetsd": "accessibility, which AXe drives", "com.apple.geod": "MapKit",
 "com.apple.contactsd": "Contacts framework, widely linked", "com.apple.accountsd": "Accounts framework, widely linked",
 "com.apple.accountsd.sync": "Accounts framework", "com.apple.itunesstored": "StoreKit testing", "com.apple.appstored": "StoreKit, app installs",
 "com.apple.amsaccountsd": "StoreKit accounts", "com.apple.ids_simd": "simulator IDS shim", "com.apple.nanoregistrylaunchd": "small; watch pairing shim",
}

SAFE = {  # features no app under test plausibly needs
 "com.apple.icloudmailagent": "Mail", "com.apple.email.maild": "Mail", "com.apple.dataaccess.dataaccessd": "Exchange/CalDAV accounts",
 "com.apple.intelligenceflowd": "Apple Intelligence", "com.apple.intelligencecontextd": "Apple Intelligence",
 "com.apple.generativeexperiencesd": "Apple Intelligence", "com.apple.modelcatalogd": "on-device models", "com.apple.modelmanagerd": "on-device models",
 "com.apple.textunderstandingd": "text understanding", "com.apple.ScreenTimeAgent": "Screen Time", "com.apple.ScreenTimeSettingsAgent": "Screen Time",
 "com.apple.UsageTrackingAgent": "Screen Time", "com.apple.assistantd": "Siri", "com.apple.assistant_cdmd": "Siri", "com.apple.siriinferenced": "Siri",
 "com.apple.sirittsd": "Siri voice", "com.apple.siriknowledged": "Siri", "com.apple.corespeechd": "Hey Siri", "com.apple.voicebankingd": "Personal Voice",
 "com.apple.homed": "HomeKit", "com.apple.homeeventsd": "HomeKit", "com.apple.remindd": "Reminders", "com.apple.suggestd": "Siri suggestions",
 "com.apple.healthd": "Health", "com.apple.fitnesscoachingd": "Fitness", "com.apple.fitnessintelligenced": "Fitness", "com.apple.sleepd": "Sleep",
 "com.apple.navd": "Maps navigation", "com.apple.WebBookmarks.webbookmarksd": "Safari bookmarks", "com.apple.SafariBookmarksSyncAgent": "Safari sync",
 "com.apple.sociallayerd": "Shared with You", "com.apple.financed": "Wallet finance", "com.apple.searchd": "Spotlight index",
 "com.apple.spotlightknowledged.updater": "Spotlight", "com.apple.parsecd": "Spotlight suggestions", "com.apple.photoanalysisd": "Photos analysis",
 "com.apple.mediaanalysisd": "media analysis", "com.apple.weatherd": "Weather", "com.apple.avatarsd": "Memoji", "com.apple.diagnosticextensionsd": "diagnostics",
 "com.apple.findmy.findmylocated": "Find My", "com.apple.ap.promotedcontentd": "ads", "com.apple.ap.adprivacyd": "ads",
 "com.apple.gamed": "Game Center", "com.apple.GameController.gamecontrollerd": "game controllers", "com.apple.jetpackassetd": "Game Center assets",
 "com.apple.carkitd": "CarPlay", "com.apple.wcd": "Watch connectivity", "com.apple.nanoregistryd": "Watch pairing", "com.apple.nanoprefsyncd.2": "Watch prefs",
 "com.apple.rapportd": "device-to-device", "com.apple.syncdefaultsd": "iCloud KVS sync", "com.apple.syncdefaultsd.sync": "iCloud KVS sync",
 "com.apple.itunescloudd": "Music library cloud", "com.apple.triald": "experiments", "com.apple.cdpd": "iCloud keychain recovery",
 "com.apple.followupd": "account follow-ups", "com.apple.communicationtrustd": "spam filtering", "com.apple.amsengagementd": "App Store marketing",
 "com.apple.telephonyutilities.callservicesd": "phone calls (CallKit apps need it)", "com.apple.FamilyControlsAgent": "Family Controls",
 "com.apple.ManagedSettingsAgent": "Screen Time settings",
}

AGGRESSIVE = {  # probably fine, but something an app or SpringBoard might lean on
 "com.apple.sharingd": "AirDrop and share sheet: the share sheet may stall", "com.apple.calaccessd": "Calendar data: breaks the Calendar widget",
 "com.apple.passd": "Wallet; SpringBoard asks it about the lock screen", "com.apple.donotdisturbd": "Focus; SpringBoard consults it for banners",
 "com.apple.biomed": "Biome event streams; many daemons write to it", "com.apple.biomesyncd": "Biome sync", "com.apple.appleaccountd": "Apple Account",
 "com.apple.akd": "AuthKit", "com.apple.akd.sync": "AuthKit", "com.apple.familycircled": "Family Sharing", "com.apple.eligibilityd": "feature eligibility",
 "com.apple.featureaccessd": "feature access", "com.apple.devicecheckd": "DeviceCheck / App Attest", "com.apple.deviceconfigurationd": "device config",
 "com.apple.DeviceConfigurationAgent": "device config", "com.apple.dmd": "device management", "com.apple.appprotectiond": "locked/hidden apps; SpringBoard asks it",
 "com.apple.mobiletimerd": "Clock alarms", "com.apple.peopled": "people suggestions in the share sheet", "com.apple.FileProvider": "Files and document pickers",
 "com.apple.FileProvider.sync": "Files", "com.apple.fileindexerd": "file indexing", "com.apple.cloudd": "CloudKit", "com.apple.cloudd.sync": "CloudKit",
 "com.apple.identityservicesd": "iMessage/FaceTime identity", "com.apple.medialibraryd": "media library", "com.apple.managedassetsd": "managed assets",
 "com.apple.assetsubscriptiond": "asset subscriptions", "com.apple.siriactionsd": "Shortcuts; App Intents may need it", "com.apple.deviceaccessd": "accessory access", "com.apple.ind": "unknown (ind)", "com.apple.replicatord": "widget/Live Activity replication to other devices",
}

def main(jobs_path, out_path):
    jobs = {j["label"]: j for j in json.load(open(jobs_path))}
    running = {l for l, j in jobs.items() if j["running_mb"]}
    for name, tier in [("keep", KEEP), ("safe", SAFE), ("aggressive", AGGRESSIVE)]:
        missing = [l for l in tier if l not in jobs]
        if missing: print(f"{name}: not in runtime: {missing}", file=sys.stderr)
    overlap = (set(KEEP) & set(SAFE)) | (set(KEEP) & set(AGGRESSIVE)) | (set(SAFE) & set(AGGRESSIVE))
    assert not overlap, overlap
    unclassified = sorted(running - set(KEEP) - set(SAFE) - set(AGGRESSIVE))
    def mb(tier):  # labels sharing one program (".sync") would double count
        return sum({jobs[l]["program"]: jobs[l]["running_mb"] for l in tier if l in jobs}.values())
    print(f"running jobs: {len(running)}; keep {len(KEEP)} ({mb(KEEP)} MB), safe {len(SAFE)} ({mb(SAFE)} MB), "
          f"aggressive {len(AGGRESSIVE)} ({mb(AGGRESSIVE)} MB); unclassified running: {unclassified}")
    profile = {
        "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        "status": "candidate: unverified until `leansim trim search` has run it",
        "tiers": {"safe": sorted(SAFE), "aggressive": sorted(AGGRESSIVE)},
        "keep": sorted(KEEP),
        "defaults": [],
        "notes": {**SAFE, **AGGRESSIVE, **{l: "keep: " + r for l, r in KEEP.items()}},
    }
    json.dump(profile, open(out_path, "w"), indent=1, sort_keys=False)

main(*sys.argv[1:3])
