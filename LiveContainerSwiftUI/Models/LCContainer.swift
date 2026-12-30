//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation
import Combine

struct LCContainerEnvProfile: Equatable {
    var idfv: String
    var bootTimeEpoch: Double
    var batteryBaseLevel: Double
    var batteryStateMode: Int      // 1 = unplugged, 2 = charging
    var batteryDriftPerHour: Double
    var diskFreeOffsetBytes: Int64
    var timezone: String           // "" = real device timezone
    var locale: String             // "" = real device locale
    var language: String           // "" = real device preferred language
    var region: String             // "" = real device region
    var isolatePasteboard: Bool
    var motionNoise: Bool
    var motionSeed: UInt32
    var motionAmplitude: Double
    var motionPitchDeg: Double
    var motionRollDeg: Double
    var brightnessBase: Double
    var volumeBase: Double
    var audioRoute: String         // "", "speaker", "headphones", "bluetooth"
    var networkType: String        // "", "wifi", "lte", "5g"
    var maskLC: Bool
    var createdAt: Double
    // HuntX 3.8.20: per-feature "off" switches. false = do not spoof, guest sees the real device value.
    var spoofIDFV: Bool
    var spoofBootTime: Bool
    var spoofBattery: Bool
    var spoofBrightness: Bool
    var spoofVolume: Bool
    // HuntX 3.8.20: keychain isolation hooks, app language override, per-slot overrides of app settings (nil = app setting).
    var isolateKeychain: Bool
    var useAppLanguage: Bool
    var hideLiveContainerOverride: Bool?
    var spoofSDKVersionOverride: Bool?

    static let validAudioRoutes: Set<String> = ["", "speaker", "headphones", "bluetooth"]
    static let validNetworkTypes: Set<String> = ["", "wifi", "lte", "5g"]

    static func generate(
        existingIDFV: String? = nil,
        timezone: String = "",
        locale: String = "",
        language: String = "",
        region: String = "",
        isolatePasteboard: Bool = true,
        motionNoise: Bool = false,
        audioRoute: String = "",
        networkType: String = "",
        maskLC: Bool = false,
        spoofIDFV: Bool = true,
        spoofBootTime: Bool = true,
        spoofBattery: Bool = true,
        spoofBrightness: Bool = true,
        spoofVolume: Bool = true,
        isolateKeychain: Bool = true,
        useAppLanguage: Bool = true,
        hideLiveContainerOverride: Bool? = nil,
        spoofSDKVersionOverride: Bool? = nil
    ) -> LCContainerEnvProfile {
        let now = Date().timeIntervalSince1970
        let cleanExisting = existingIDFV?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let idfv = cleanExisting.isEmpty ? UUID().uuidString : cleanExisting

        let daysAgo = Double.random(in: 1.0...14.0)
        let bootTimeEpoch = now - daysAgo * 86400.0

        let batteryBaseLevel = (Double.random(in: 0.28...0.89) * 100.0).rounded() / 100.0
        let isCharging = Int.random(in: 0..<4) == 0
        let batteryStateMode = isCharging ? 2 : 1
        let batteryDriftPerHour = isCharging
            ? Double.random(in: 0.08...0.18)
            : -Double.random(in: 0.04...0.09)

        let magMB = Double.random(in: 256.0...4096.0)
        let magBytes = Int64(magMB * 1024.0 * 1024.0)
        let diskFreeOffsetBytes = Bool.random() ? magBytes : -magBytes

        let motionSeed = UInt32.random(in: 1...UInt32.max)
        let motionAmplitude = (Double.random(in: 0.75...1.35) * 100.0).rounded() / 100.0
        let motionPitchDeg = (Double.random(in: 32.0...58.0) * 10.0).rounded() / 10.0
        let motionRollDeg = (Double.random(in: -8.0...8.0) * 10.0).rounded() / 10.0
        let brightnessBase = (Double.random(in: 0.35...0.82) * 100.0).rounded() / 100.0
        let volumeBase = (Double.random(in: 0.22...0.76) * 100.0).rounded() / 100.0

        let cleanRoute = audioRoute.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanNet = networkType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return LCContainerEnvProfile(
            idfv: idfv,
            bootTimeEpoch: bootTimeEpoch,
            batteryBaseLevel: batteryBaseLevel,
            batteryStateMode: batteryStateMode,
            batteryDriftPerHour: batteryDriftPerHour,
            diskFreeOffsetBytes: diskFreeOffsetBytes,
            timezone: timezone.trimmingCharacters(in: .whitespacesAndNewlines),
            locale: locale.trimmingCharacters(in: .whitespacesAndNewlines),
            language: language.trimmingCharacters(in: .whitespacesAndNewlines),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines),
            isolatePasteboard: isolatePasteboard,
            motionNoise: motionNoise,
            motionSeed: motionSeed,
            motionAmplitude: motionAmplitude,
            motionPitchDeg: motionPitchDeg,
            motionRollDeg: motionRollDeg,
            brightnessBase: brightnessBase,
            volumeBase: volumeBase,
            audioRoute: validAudioRoutes.contains(cleanRoute) ? cleanRoute : "",
            networkType: validNetworkTypes.contains(cleanNet) ? cleanNet : "",
            maskLC: maskLC,
            createdAt: now,
            spoofIDFV: spoofIDFV,
            spoofBootTime: spoofBootTime,
            spoofBattery: spoofBattery,
            spoofBrightness: spoofBrightness,
            spoofVolume: spoofVolume,
            isolateKeychain: isolateKeychain,
            useAppLanguage: useAppLanguage,
            hideLiveContainerOverride: hideLiveContainerOverride,
            spoofSDKVersionOverride: spoofSDKVersionOverride
        )
    }

    init(
        idfv: String,
        bootTimeEpoch: Double,
        batteryBaseLevel: Double,
        batteryStateMode: Int,
        batteryDriftPerHour: Double,
        diskFreeOffsetBytes: Int64,
        timezone: String,
        locale: String,
        language: String,
        region: String,
        isolatePasteboard: Bool,
        motionNoise: Bool,
        motionSeed: UInt32,
        motionAmplitude: Double,
        motionPitchDeg: Double,
        motionRollDeg: Double,
        brightnessBase: Double,
        volumeBase: Double,
        audioRoute: String,
        networkType: String,
        maskLC: Bool,
        createdAt: Double,
        spoofIDFV: Bool = true,
        spoofBootTime: Bool = true,
        spoofBattery: Bool = true,
        spoofBrightness: Bool = true,
        spoofVolume: Bool = true,
        isolateKeychain: Bool = true,
        useAppLanguage: Bool = true,
        hideLiveContainerOverride: Bool? = nil,
        spoofSDKVersionOverride: Bool? = nil
    ) {
        self.idfv = idfv
        self.bootTimeEpoch = bootTimeEpoch
        self.batteryBaseLevel = batteryBaseLevel
        self.batteryStateMode = batteryStateMode
        self.batteryDriftPerHour = batteryDriftPerHour
        self.diskFreeOffsetBytes = diskFreeOffsetBytes
        self.timezone = timezone
        self.locale = locale
        self.language = language
        self.region = region
        self.isolatePasteboard = isolatePasteboard
        self.motionNoise = motionNoise
        self.motionSeed = motionSeed
        self.motionAmplitude = motionAmplitude
        self.motionPitchDeg = motionPitchDeg
        self.motionRollDeg = motionRollDeg
        self.brightnessBase = brightnessBase
        self.volumeBase = volumeBase
        self.audioRoute = audioRoute
        self.networkType = networkType
        self.maskLC = maskLC
        self.createdAt = createdAt
        self.spoofIDFV = spoofIDFV
        self.spoofBootTime = spoofBootTime
        self.spoofBattery = spoofBattery
        self.spoofBrightness = spoofBrightness
        self.spoofVolume = spoofVolume
        self.isolateKeychain = isolateKeychain
        self.useAppLanguage = useAppLanguage
        self.hideLiveContainerOverride = hideLiveContainerOverride
        self.spoofSDKVersionOverride = spoofSDKVersionOverride
    }

    init?(dict: [String: Any]) {
        guard let idfv = dict["idfv"] as? String, !idfv.isEmpty else {
            return nil
        }
        let now = Date().timeIntervalSince1970
        let boot = (dict["bootTimeEpoch"] as? NSNumber)?.doubleValue ?? (now - 3.0 * 86400.0)
        let batLevel = (dict["batteryBaseLevel"] as? NSNumber)?.doubleValue ?? 0.64
        let batMode = (dict["batteryStateMode"] as? NSNumber)?.intValue ?? 1
        let batDrift = (dict["batteryDriftPerHour"] as? NSNumber)?.doubleValue ?? (batMode == 2 ? 0.12 : -0.06)
        let diskOff = (dict["diskFreeOffsetBytes"] as? NSNumber)?.int64Value ?? 0
        let tz = (dict["timezone"] as? String) ?? ""
        let loc = (dict["locale"] as? String) ?? ""
        let lang = (dict["language"] as? String) ?? ""
        let reg = (dict["region"] as? String) ?? ""
        let isoPB = (dict["isolatePasteboard"] as? NSNumber)?.boolValue ?? true
        let mNoise = (dict["motionNoise"] as? NSNumber)?.boolValue ?? false
        let mSeed = (dict["motionSeed"] as? NSNumber)?.uint32Value ?? UInt32.random(in: 1...UInt32.max)
        let mAmp = (dict["motionAmplitude"] as? NSNumber)?.doubleValue ?? 1.0
        let mPitch = (dict["motionPitchDeg"] as? NSNumber)?.doubleValue ?? 45.0
        let mRoll = (dict["motionRollDeg"] as? NSNumber)?.doubleValue ?? 0.0
        let bright = (dict["brightnessBase"] as? NSNumber)?.doubleValue ?? 0.58
        let vol = (dict["volumeBase"] as? NSNumber)?.doubleValue ?? 0.45
        let route = ((dict["audioRoute"] as? String) ?? "").lowercased()
        let net = ((dict["networkType"] as? String) ?? "").lowercased()
        let mask = (dict["maskLC"] as? NSNumber)?.boolValue ?? false
        let created = (dict["createdAt"] as? NSNumber)?.doubleValue ?? now
        let sIDFV = (dict["spoofIDFV"] as? NSNumber)?.boolValue ?? true
        let sBoot = (dict["spoofBootTime"] as? NSNumber)?.boolValue ?? true
        let sBattery = (dict["spoofBattery"] as? NSNumber)?.boolValue ?? true
        let sBright = (dict["spoofBrightness"] as? NSNumber)?.boolValue ?? true
        let sVolume = (dict["spoofVolume"] as? NSNumber)?.boolValue ?? true
        let isoKC = (dict["isolateKeychain"] as? NSNumber)?.boolValue ?? true
        let useAppLang = (dict["useAppLanguage"] as? NSNumber)?.boolValue ?? true
        let hideLCOverride = (dict["hideLiveContainer"] as? NSNumber)?.boolValue
        let sdkOverride = (dict["spoofSDKVersion"] as? NSNumber)?.boolValue

        self.init(
            idfv: idfv,
            bootTimeEpoch: boot,
            batteryBaseLevel: batLevel,
            batteryStateMode: batMode,
            batteryDriftPerHour: batDrift,
            diskFreeOffsetBytes: diskOff,
            timezone: tz,
            locale: loc,
            language: lang,
            region: reg,
            isolatePasteboard: isoPB,
            motionNoise: mNoise,
            motionSeed: mSeed,
            motionAmplitude: mAmp,
            motionPitchDeg: mPitch,
            motionRollDeg: mRoll,
            brightnessBase: bright,
            volumeBase: vol,
            audioRoute: Self.validAudioRoutes.contains(route) ? route : "",
            networkType: Self.validNetworkTypes.contains(net) ? net : "",
            maskLC: mask,
            createdAt: created,
            spoofIDFV: sIDFV,
            spoofBootTime: sBoot,
            spoofBattery: sBattery,
            spoofBrightness: sBright,
            spoofVolume: sVolume,
            isolateKeychain: isoKC,
            useAppLanguage: useAppLang,
            hideLiveContainerOverride: hideLCOverride,
            spoofSDKVersionOverride: sdkOverride
        )
    }

    func toPlistDict() -> [String: Any] {
        var dict: [String: Any] = [
            "idfv": idfv,
            "bootTimeEpoch": bootTimeEpoch,
            "batteryBaseLevel": batteryBaseLevel,
            "batteryStateMode": batteryStateMode,
            "batteryDriftPerHour": batteryDriftPerHour,
            "diskFreeOffsetBytes": NSNumber(value: diskFreeOffsetBytes),
            "timezone": timezone,
            "locale": locale,
            "language": language,
            "region": region,
            "isolatePasteboard": isolatePasteboard,
            "motionNoise": motionNoise,
            "motionSeed": NSNumber(value: motionSeed),
            "motionAmplitude": motionAmplitude,
            "motionPitchDeg": motionPitchDeg,
            "motionRollDeg": motionRollDeg,
            "brightnessBase": brightnessBase,
            "volumeBase": volumeBase,
            "audioRoute": audioRoute,
            "networkType": networkType,
            "maskLC": maskLC,
            "createdAt": createdAt,
            "spoofIDFV": spoofIDFV,
            "spoofBootTime": spoofBootTime,
            "spoofBattery": spoofBattery,
            "spoofBrightness": spoofBrightness,
            "spoofVolume": spoofVolume,
            "isolateKeychain": isolateKeychain,
            "useAppLanguage": useAppLanguage
        ]
        if let hideLiveContainerOverride {
            dict["hideLiveContainer"] = hideLiveContainerOverride
        }
        if let spoofSDKVersionOverride {
            dict["spoofSDKVersion"] = spoofSDKVersionOverride
        }
        return dict
    }

    func toJSONDict() -> [String: Any] {
        let now = Date().timeIntervalSince1970
        let uptimeSec = max(0.0, now - bootTimeEpoch)
        return [
            "idfv": idfv,
            "boot_time_epoch": Int64(bootTimeEpoch),
            "uptime_sec": Int64(uptimeSec),
            "battery_base_level": (batteryBaseLevel * 100.0).rounded() / 100.0,
            "battery_state": batteryStateMode == 2 ? "charging" : "unplugged",
            "disk_free_offset_bytes": diskFreeOffsetBytes,
            "timezone": timezone,
            "locale": locale,
            "language": language,
            "region": region,
            "isolate_pasteboard": isolatePasteboard,
            "motion_noise": motionNoise,
            "motion_pitch_deg": motionPitchDeg,
            "motion_roll_deg": motionRollDeg,
            "motion_amplitude": motionAmplitude,
            "brightness_base": (brightnessBase * 100.0).rounded() / 100.0,
            "volume_base": (volumeBase * 100.0).rounded() / 100.0,
            "audio_route": audioRoute,
            "network_type": networkType,
            "mask_lc": maskLC,
            "created_at": Int64(createdAt),
            "battery_drift_per_hour": batteryDriftPerHour,
            "motion_seed": Int64(motionSeed),
            "spoof_idfv": spoofIDFV,
            "spoof_boot_time": spoofBootTime,
            "spoof_battery": spoofBattery,
            "spoof_brightness": spoofBrightness,
            "spoof_volume": spoofVolume,
            "isolate_keychain": isolateKeychain,
            "use_app_language": useAppLanguage,
            "hide_live_container": hideLiveContainerOverride.map { $0 as Any } ?? NSNull(),
            "spoof_sdk_version": spoofSDKVersionOverride.map { $0 as Any } ?? NSNull()
        ]
    }
}

@objc(LCContainer)
@objcMembers
class LCContainer: NSObject, ObservableObject {
    @Published dynamic var folderName : String
    @Published dynamic var name : String
    @Published dynamic var isShared : Bool
    
    @Published dynamic var storageBookMark: Data?
    @Published dynamic var resolvedContainerURL: URL?
    @Published dynamic var bookmarkResolved = false
    @nonobjc var bookmarkResolveContinuation: UnsafeContinuation<(), Never>? = nil
    
    @Published dynamic var isolateAppGroup : Bool

    @Published dynamic var spoofIdentifierForVendor : Bool {
        didSet {
            if spoofIdentifierForVendor && spoofedIdentifier == nil {
                spoofedIdentifier = UUID().uuidString
            }
        }
    }
    public var spoofedIdentifier: String?
    @nonobjc public var envProfile: LCContainerEnvProfile?
    private var infoDict : [String:Any]?
    public var containerURL : URL {
        if let resolvedContainerURL {
            return resolvedContainerURL
        }
        
        if isShared {
            return LCPath.lcGroupDataPath.appendingPathComponent("\(folderName)")
        } else {
            return LCPath.dataPath.appendingPathComponent("\(folderName)")
        }
    }
    private var infoDictUrl : URL {
        return containerURL.appendingPathComponent("LCContainerInfo.plist")
    }
    public var keychainGroupId : Int {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return -1
            }
            return infoDict["keychainGroupId"] as? Int ?? -1
        }
    }
    
    public var appIdentifier : String? {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return nil
            }
            return infoDict["appIdentifier"] as? String ?? nil
        }
    }
    
    init(folderName: String, name: String, isShared : Bool, isolateAppGroup: Bool = false, spoofIdentifierForVendor: Bool = false, bookmarkData: Data? = nil, resolvedContainerURL: URL? = nil) {
        self.folderName = folderName
        self.name = name
        self.isShared = isShared
        self.isolateAppGroup = isolateAppGroup
        self.spoofIdentifierForVendor = spoofIdentifierForVendor
        self.storageBookMark = bookmarkData
        self.resolvedContainerURL = resolvedContainerURL
        super.init()
    }
    
    convenience init(infoDict : [String : Any], isShared : Bool) {
        let bookmarkData : Data? = infoDict["bookmarkData"] as? Data
        
        self.init(folderName: infoDict["folderName"] as? String ?? "ERROR",
                  name: infoDict["name"] as? String ?? "ERROR",
                  isShared: isShared,
                  isolateAppGroup: false,
                  spoofIdentifierForVendor: false,
                  bookmarkData: bookmarkData,
                  resolvedContainerURL: nil
        )
        
        if let bookmarkData {

                do {
                    var isStale = false
                    let url = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)

                    self.resolvedContainerURL = url

                } catch {
                    print(error.localizedDescription)
                }

                self.bookmarkResolved = true
        }
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoDictUrl), format: nil)
            if let plistInfo = plistInfo as? [String : Any] {
                isolateAppGroup = plistInfo["isolateAppGroup"] as? Bool ?? false
                spoofIdentifierForVendor = plistInfo["spoofIdentifierForVendor"] as? Bool ?? false
                spoofedIdentifier = plistInfo["spoofedIdentifierForVendor"] as? String
                if let envDict = plistInfo["envProfile"] as? [String : Any] {
                    envProfile = LCContainerEnvProfile(dict: envDict)
                }
            }
        } catch {
            
        }
    }
    
    func toDict() -> [String : Any] {
        var ans : [String: Any] = [
            "folderName" : folderName,
            "name" : name
        ]
        if let storageBookMark {
            ans["bookmarkData"] = storageBookMark
        }
        return ans
    }
    
    @nonobjc @discardableResult
    func ensureEnvProfile(appIdentifier: String) -> LCContainerEnvProfile {
        if let existing = envProfile {
            return existing
        }
        let generated = LCContainerEnvProfile.generate(existingIDFV: spoofedIdentifier)
        envProfile = generated
        spoofIdentifierForVendor = true
        spoofedIdentifier = generated.idfv
        let kcGroup = keychainGroupId >= 0 ? keychainGroupId : Int.random(in: 1..<SharedModel.keychainAccessGroupCount)
        makeLCContainerInfoPlist(appIdentifier: appIdentifier, keychainGroupId: kcGroup)
        return generated
    }

    @nonobjc @discardableResult
    func regenerateEnvProfile(appIdentifier: String, preserveLocaleOverrides: Bool = true) -> LCContainerEnvProfile {
        let prev = envProfile
        let fresh = LCContainerEnvProfile.generate(
            existingIDFV: nil,
            timezone: preserveLocaleOverrides ? (prev?.timezone ?? "") : "",
            locale: preserveLocaleOverrides ? (prev?.locale ?? "") : "",
            language: preserveLocaleOverrides ? (prev?.language ?? "") : "",
            region: preserveLocaleOverrides ? (prev?.region ?? "") : "",
            isolatePasteboard: prev?.isolatePasteboard ?? true,
            motionNoise: prev?.motionNoise ?? false,
            audioRoute: preserveLocaleOverrides ? (prev?.audioRoute ?? "") : "",
            networkType: preserveLocaleOverrides ? (prev?.networkType ?? "") : "",
            maskLC: prev?.maskLC ?? false,
            spoofIDFV: prev?.spoofIDFV ?? true,
            spoofBootTime: prev?.spoofBootTime ?? true,
            spoofBattery: prev?.spoofBattery ?? true,
            spoofBrightness: prev?.spoofBrightness ?? true,
            spoofVolume: prev?.spoofVolume ?? true,
            isolateKeychain: prev?.isolateKeychain ?? true,
            useAppLanguage: prev?.useAppLanguage ?? true,
            hideLiveContainerOverride: prev?.hideLiveContainerOverride,
            spoofSDKVersionOverride: prev?.spoofSDKVersionOverride
        )
        envProfile = fresh
        spoofedIdentifier = fresh.idfv
        let kcGroup = keychainGroupId >= 0 ? keychainGroupId : Int.random(in: 1..<SharedModel.keychainAccessGroupCount)
        makeLCContainerInfoPlist(appIdentifier: appIdentifier, keychainGroupId: kcGroup)
        return fresh
    }
    
    func makeLCContainerInfoPlist(appIdentifier : String, keychainGroupId : Int) {
        if envProfile == nil {
            let generated = LCContainerEnvProfile.generate(existingIDFV: spoofedIdentifier)
            envProfile = generated
        }
        if let profile = envProfile {
            // HuntX 3.8.20: spoof_idfv=false -> LCBootstrap must not install the IDFV hook either.
            spoofIdentifierForVendor = profile.spoofIDFV
            spoofedIdentifier = profile.idfv
        }
        infoDict = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : keychainGroupId,
            "isolateAppGroup" : isolateAppGroup,
            "spoofIdentifierForVendor": spoofIdentifierForVendor
        ]
        if let spoofedIdentifier {
            infoDict!["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        if let envProfile {
            infoDict!["envProfile"] = envProfile.toPlistDict()
        }
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict as Any, format: .binary, options: 0)
            try plistData.write(to: infoDictUrl)
        } catch {
            
        }
    }
    
    func reloadInfoPlist() {
        infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
    }

    func loadName() {
        reloadInfoPlist()
        guard let infoDict else {
            return
        }
        name = infoDict["name"] as? String ?? "ERROR"
        isolateAppGroup = infoDict["isolateAppGroup"] as? Bool ?? false
        spoofIdentifierForVendor = infoDict["spoofIdentifierForVendor"] as? Bool ?? false
        spoofedIdentifier = infoDict["spoofedIdentifierForVendor"] as? String
        if let envDict = infoDict["envProfile"] as? [String : Any] {
            envProfile = LCContainerEnvProfile(dict: envDict)
        }
    }
}

extension LCAppInfo {
    @objc var containers : [LCContainer] {
        get {
            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }
            
            var upgrade = false
            // upgrade
            if let oldDataUUID = dataUUID, containerInfo == nil {
                containerInfo = [[
                    "folderName": oldDataUUID,
                    "name": oldDataUUID
                ]]
                upgrade = true
            }
            let dictArr = containerInfo as? [[String : Any]] ?? []
            return dictArr.map{ dict in
                let ans = LCContainer(infoDict: dict, isShared: isShared)
                if upgrade {
                    ans.makeLCContainerInfoPlist(appIdentifier: bundleIdentifier()!, keychainGroupId: 0)
                }
                return ans
            }
        }
        set {
            containerInfo = newValue.map { container in
                return container.toDict()
            }
        }
    }

}
