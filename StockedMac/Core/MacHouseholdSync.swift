// MacHouseholdSync.swift — the Mac joins your existing kitchen.
//
// This is the seam that makes the Mac app useful without coupling it to the iOS project.
// The two apps share no code and no bundle identifier; what they share is the household
// wire protocol on the Stocked Worker. The Mac joins with the same eight-character code the
// phone uses plus a single-use secret invitation, becomes another member device, and pushes and pulls the same JSON.
//
// Every route, body key and merge rule below is matched to Stocked/HouseholdSync.swift on
// iOS. Rename a key here and the two stop agreeing — the phone will quietly ignore what
// the Mac sends. When the iOS protocol changes, change it here in the same commit.
//
//   POST /household/create      ["ownerName", "memberId"]                 → ["code", "household"]
//   POST /household/join        ["code", "memberName", "memberId"]        → ["ok", "household"]
//   POST /household/pull        ["code", "since"]                         → ["household"]
//   POST /household/push        ["code", "actorId", …payload]             → ["household"]
//   POST /household/leave       ["code", "memberName", "memberId"]        → ["ok"]
//   POST /household/setname     ["code", "actorId", "memberId", "name"]   → ["ok"]
//   POST /household/setrole     ["code", "actorId", "memberId", "role"]   → ["ok"]
//   POST /household/regenerate  ["code"]                                  → ["code"]
//   POST /household/presence    ["code"]                                  → ["members"]

import Foundation
import LocalAuthentication
import AppKit
import Observation
import CryptoKit
import os
import Security

// MARK: - Merge policy
//
// Copied verbatim from Stocked/HouseholdMergePolicy.swift. Last-write-wins with a
// deterministic tie-break, so two devices that edit the same item in the same millisecond
// converge on the same answer instead of ping-ponging forever.

nonisolated enum HouseholdMergePolicy {
    static func remoteWins(remoteUpdatedAt: Double, remoteWriterID: String,
                           localUpdatedAt: Double, localWriterID: String) -> Bool {
        if remoteUpdatedAt != localUpdatedAt { return remoteUpdatedAt > localUpdatedAt }
        guard remoteWriterID != localWriterID else { return false }
        return remoteWriterID > localWriterID
    }
    static func advancedRevision(local: Int, remote: Int) -> Int { max(local, remote) }
}

// MARK: - Member

nonisolated struct MacHouseholdMember: Identifiable, Hashable, Sendable {
    nonisolated enum Role: String, CaseIterable, Sendable {
        case owner, manager, adult, teen, kid, member

        var label: String {
            switch self {
            case .owner:   return "Owner"
            case .manager: return "Manager"
            case .adult:   return "Adult"
            case .teen:    return "Teen"
            case .kid:     return "Kid"
            case .member:  return "Member"
            }
        }
        var canAdd: Bool    { self != .kid }
        var canEdit: Bool   { self != .kid }
        var canRemove: Bool { self == .owner || self == .manager || self == .adult }
        var canManageMembers: Bool { self == .owner || self == .manager }
    }

    var id: String
    var name: String
    var role: Role = .member
    var customLabel: String? = nil
    var isOnline: Bool = false
    var isMe: Bool = false

    var displayLabel: String {
        if let customLabel, !customLabel.isEmpty { return customLabel }
        return role.label
    }
}

// MARK: - Sync engine

@MainActor
@Observable
final class MacHouseholdSync {

    nonisolated enum Status: Equatable, Sendable {
        case idle
        case syncing
        case repairing(Int)
        case synced(Date)
        case failed(String)

        var isBusy: Bool {
            if case .syncing = self { return true }
            if case .repairing = self { return true }
            return false
        }
        var message: String {
            switch self {
            case .idle:            return "Not synced yet"
            case .syncing:         return "Syncing…"
            case .repairing:       return "Repairing household storage…"
            case .synced(let at):  return "Last synced \(Self.formatter.string(from: at))"
            case .failed(let why): return why
            }
        }
        private static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .none
            f.timeStyle = .short
            return f
        }()
    }

    // ── Identity ─────────────────────────────────────────────────────────────
    /// The household code. Empty = this Mac hasn't joined a kitchen.
    private(set) var code: String = ""
    /// Stable per-device id. Generated once and kept — it is this Mac's `lastWriterID`,
    /// which is what makes last-write-wins deterministic across devices.
    private(set) var memberID: String = ""
    /// This device's display name in the member list. Written through `setDisplayName(_:)`
    /// when the change should reach the household; assigning it directly only changes the
    /// local label until the next `persistIdentity()`. No `didSet` here on purpose — the
    /// @Observable macro rewrites stored properties into accessors, and a property
    /// observer cannot coexist with that.
    var memberName: String = ""
    private(set) var householdName: String = ""
    private(set) var members: [MacHouseholdMember] = []
    private(set) var status: Status = .idle
    private(set) var lastPulledAt: Double = 0

    /// Categories to sync. Off by default for none of them — the point of joining is to
    /// share — but each can be turned off in Settings if the Mac should stay out of one.
    var syncInventory = true
    var syncGrocery   = true
    var syncRecipes   = true
    var syncPlan      = true

    var isJoined: Bool { !code.isEmpty }

    /// Images larger than this are dropped from a synced recipe. The Worker's KV values
    /// have a hard ceiling; a single 4 MB plate photo would blow the whole payload and the
    /// push would fail for every item in it, not just that recipe.
    nonisolated static let maxSyncedImageBytes = 180_000

    /// Maximum recipe bytes per request. Large libraries are split into complete,
    /// sequential batches; this is a batch target, never a reason to drop old recipes.
    nonisolated static let maxPushBodyBytes = 700_000

    @ObservationIgnored private var membershipEpoch: UInt64 = 0
    @ObservationIgnored private var autoSyncTask: Task<Void, Never>?

    private let log = Logger(subsystem: "com.sowens.StockedMac", category: "household")
    private let defaults = UserDefaults.standard

    // Tombstones. A deletion has to be transmitted as a fact — otherwise the next pull
    // resurrects the item from another device's copy. These accumulate until a push
    // succeeds, then clear.
    private var pendingInventoryDeletes: Set<String> = []
    private var pendingGroceryDeletes:   Set<String> = []
    private var pendingRecipeDeletes:    Set<String> = []
    private var pendingMealDeletes:      Set<String> = []

    init() { loadIdentity() }

    // MARK: - Identity persistence

    private enum Key {
        static let code   = "mac_household_code_v1"
        static let member = "mac_member_id_v1"
        static let name   = "mac_member_name_v1"
        static let hname  = "mac_household_name_v1"
        static let since  = "mac_household_since_v1"
        static let syncInv = "mac_sync_inventory_v1"
        static let syncGro = "mac_sync_grocery_v1"
        static let syncRec = "mac_sync_recipes_v1"
        static let syncPln = "mac_sync_plan_v1"
        static let recipeVersions = "mac_household_recipe_versions_v2"
        static let localStateVersion = "mac_household_local_state_v1"
    }

    private func loadIdentity() {
        code          = defaults.string(forKey: Key.code) ?? ""
        householdName = defaults.string(forKey: Key.hname) ?? ""
        lastPulledAt  = defaults.double(forKey: Key.since)
        pendingInventoryDeletes = Set(defaults.stringArray(forKey: "mac_household_pending_inv_v1") ?? [])
        pendingGroceryDeletes = Set(defaults.stringArray(forKey: "mac_household_pending_gro_v1") ?? [])
        pendingRecipeDeletes = Set(defaults.stringArray(forKey: "mac_household_pending_rec_v1") ?? [])
        pendingMealDeletes = Set(defaults.stringArray(forKey: "mac_household_pending_meal_v1") ?? [])

        if let existing = defaults.string(forKey: Key.member), !existing.isEmpty {
            memberID = existing
        } else {
            memberID = "mac-" + UUID().uuidString.prefix(12)
            defaults.set(memberID, forKey: Key.member)
        }
        memberName = defaults.string(forKey: Key.name) ?? (Host.current().localizedName ?? "Mac")

        if defaults.object(forKey: Key.syncInv) != nil {
            syncInventory = defaults.bool(forKey: Key.syncInv)
            syncGrocery   = defaults.bool(forKey: Key.syncGro)
            syncRecipes   = defaults.bool(forKey: Key.syncRec)
            syncPlan      = defaults.bool(forKey: Key.syncPln)
        }

        // Write the resolved identity straight back, so the generated member id and the
        // machine-name default are on disk from the very first launch rather than being
        // re-derived (and re-randomised) if the app is quit before anything else saves.
        persistIdentity()
    }

    private func persistIdentity() {
        defaults.set(code, forKey: Key.code)
        defaults.set(memberID, forKey: Key.member)
        defaults.set(memberName, forKey: Key.name)
        defaults.set(householdName, forKey: Key.hname)
        defaults.set(lastPulledAt, forKey: Key.since)
        defaults.set(Array(pendingInventoryDeletes), forKey: "mac_household_pending_inv_v1")
        defaults.set(Array(pendingGroceryDeletes), forKey: "mac_household_pending_gro_v1")
        defaults.set(Array(pendingRecipeDeletes), forKey: "mac_household_pending_rec_v1")
        defaults.set(Array(pendingMealDeletes), forKey: "mac_household_pending_meal_v1")
    }

    func persistPreferences() {
        defaults.set(syncInventory, forKey: Key.syncInv)
        defaults.set(syncGrocery,   forKey: Key.syncGro)
        defaults.set(syncRecipes,   forKey: Key.syncRec)
        defaults.set(syncPlan,      forKey: Key.syncPln)
    }

    // MARK: - Transport

    /// One POST helper for every household route. Household writes are idempotent (rows
    /// merge by id/revision), so transient transport failures can be retried safely.
    /// Large recipe pushes need more headroom than presence and incremental pulls: the
    /// Worker may merge hundreds of recipes and return the complete household on the
    /// final batch.
    private func post(_ path: String, _ body: [String: Any]) async -> [String: Any]? {
        guard let url = MacHouseholdTransport.url(for: path) else { return nil }
        guard JSONSerialization.isValidJSONObject(body) else {
            status = .failed("Couldn't build that request.")
            return nil
        }

        let requestEpoch = membershipEpoch
        let requestMember = memberID
        let credentialMode = MacHouseholdCredential.Mode(forPOSTPath: path)
        let credentialLookup = Task.detached(priority: credentialMode == .explicitEnrollment ? .userInitiated : .utility) {
            MacHouseholdCredential.load(mode: credentialMode)
        }
        let resolved = await withTaskCancellationHandler {
            await credentialLookup.value
        } onCancel: {
            credentialLookup.cancel()
        }
        guard requestEpoch == membershipEpoch, requestMember == memberID, !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let credential = resolved else {
            status = .failed("Your secure household key is unavailable. Unlock your Mac and try again.")
            return nil
        }
        request.setValue(requestMember, forHTTPHeaderField: "X-Household-Member")
        request.setValue(credential, forHTTPHeaderField: "X-Household-Credential")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let isHouseholdPush = path == "/household/push"
        request.timeoutInterval = isHouseholdPush ? 30 : 12

        let repairDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2)]
        for attempt in 0...repairDelays.count {
          guard requestEpoch == membershipEpoch, !Task.isCancelled else { return nil }
          do {
            let (data, response) = try await MacHouseholdTransport.session.data(for: request)
            guard requestEpoch == membershipEpoch, !Task.isCancelled else { return nil }
            guard let http = response as? HTTPURLResponse else { return nil }

            if http.statusCode == 429 {
                let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                // Retry-After may be seconds or an HTTP date; either way the auto-sync loop
                // must not poll again before the server's stated minimum.
                let cooldown = MacWorkerClient.retryAfter(http.value(forHTTPHeaderField: "Retry-After")) ?? 60
                serverCooldownUntil = Date().addingTimeInterval(min(max(cooldown, 1), 3_600))
                status = .failed(retry.map { "Too many requests — try again in \($0)s." }
                                 ?? "Too many requests — try again shortly.")
                return nil
            }

            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

            guard (200..<300).contains(http.statusCode) else {
                let detail = object?["error"] as? String
                let code = object?["code"] as? String
                if code == "householdCrash" || (http.statusCode == 503 && code != "kvQuota") {
                    if attempt < repairDelays.count {
                        status = .repairing(attempt + 1)
                        try? await Task.sleep(for: repairDelays[attempt])
                        guard requestEpoch == membershipEpoch, !Task.isCancelled else { return nil }
                        continue
                    }
                    status = .failed(detail ?? "Household storage repair couldn't finish. Sync will retry automatically.")
                } else if code == "kvQuota" {
                    status = .failed(detail ?? "Household storage is temporarily unavailable.")
                } else {
                    status = .failed(detail ?? "The server returned an error (\(http.statusCode)).")
                }
                return nil
            }
            return object
          } catch is CancellationError {
            return nil
          } catch let error as URLError
              where Self.isRecoverableTransportError(error) && attempt < repairDelays.count {
            guard requestEpoch == membershipEpoch, !Task.isCancelled else { return nil }
            status = .repairing(attempt + 1)
            log.warning(
                "household \(path, privacy: .public) transport retry \(attempt + 1, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            try? await Task.sleep(for: repairDelays[attempt])
            guard requestEpoch == membershipEpoch, !Task.isCancelled else { return nil }
            continue
          } catch {
            guard requestEpoch == membershipEpoch, !Task.isCancelled else { return nil }
            log.error("household \(path, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            status = .failed("Couldn't reach Stocked. Check your connection.")
            return nil
          }
        }
        return nil
    }

    private nonisolated static func isRecoverableTransportError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .dnsLookupFailed,
             .networkConnectionLost,
             .notConnectedToInternet,
             .resourceUnavailable:
            return true
        default:
            return false
        }
    }

    // MARK: - Membership

    /// Acknowledgments belong to one membership. Invalidate them before any transition
    /// suspends so an old in-flight sync cannot repopulate a new household's cache.
    @discardableResult
    private func beginMembershipChange() -> UInt64 {
        membershipEpoch &+= 1
        defaults.removeObject(forKey: Key.recipeVersions)
        defaults.removeObject(forKey: Key.localStateVersion)
        return membershipEpoch
    }

    /// Start a brand-new household from the Mac. Returns the code to share.
    @discardableResult
    func createHousehold(ownerName: String) async -> String? {
        let transitionEpoch = beginMembershipChange()
        status = .syncing
        let trimmed = ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let response = await post("/household/create",
                                        ["ownerName": trimmed.isEmpty ? memberName : trimmed,
                                         "memberId": memberID]),
              let newCode = response["code"] as? String, !newCode.isEmpty else {
            guard transitionEpoch == membershipEpoch, !Task.isCancelled else { return nil }
            if case .syncing = status { status = .failed("Couldn't create the household.") }
            return nil
        }
        guard transitionEpoch == membershipEpoch, !Task.isCancelled else { return nil }
        code = newCode
        if !trimmed.isEmpty { memberName = trimmed }
        readMembers(from: response["household"] as? [String: Any])
        lastPulledAt = 0
        persistIdentity()
        status = .synced(Date())
        return newCode
    }

    /// Join the kitchen the phone already has. This is the normal path.
    func join(code newCode: String, as name: String) async -> Bool {
        let transitionEpoch = beginMembershipChange()
        let parsed = MacHouseholdInvite.parse(newCode)
        let cleanCode = parsed.code
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else {
            status = .failed("Enter the household code or paste an invite link.")
            return false
        }
        status = .syncing
        guard let response = await post("/household/join",
                                        ["code": cleanCode,
                                         "memberName": cleanName.isEmpty ? memberName : cleanName,
                                         "invite": parsed.invite ?? "", "memberId": memberID]),
              (response["ok"] as? Bool) == true else {
            guard transitionEpoch == membershipEpoch, !Task.isCancelled else { return false }
            if case .syncing = status { status = .failed("That code didn't work. Check it and try again.") }
            return false
        }
        guard transitionEpoch == membershipEpoch, !Task.isCancelled else { return false }
        code = cleanCode
        if !cleanName.isEmpty { memberName = cleanName }
        readMembers(from: response["household"] as? [String: Any])
        lastPulledAt = 0          // force a full pull so the Mac starts with everything
        persistIdentity()
        status = .synced(Date())
        return true
    }

    func ownerQuickCode(regenerate: Bool) async throws -> String? {
        guard isJoined else { return nil }
        let epoch=membershipEpoch, id=code, device=memberID
        let key=await Task.detached { MacHouseholdCredential.load(mode:.noninteractiveExisting) }.value
        guard epoch == membershipEpoch, !Task.isCancelled, let key else { throw QuickHouseholdTransport.Failure.verification }
        let reply=try await QuickHouseholdTransport.send(["kind":regenerate ? "rotate" : "get","household":id],deviceID:device,credential:key)
        guard epoch == membershipEpoch, !Task.isCancelled else { return nil }
        return reply.inviteCode
    }

    func joinQuick(code entry: String, as name: String, apple: QuickHouseholdAppleFlow, into store: MacKitchenStore) async -> Bool {
        guard !isJoined, entry.count == 4 else { return false }
        let epoch = beginMembershipChange(), device = memberID
        status = .syncing
        do {
            guard let key = await Task.detached(priority: .userInitiated, operation: {
                MacHouseholdCredential.load(mode: .explicitEnrollment)
            }).value else { throw QuickHouseholdTransport.Failure.verification }
            let proof = try await QuickHouseholdTransport.send(["kind":"challenge","platform":"mac"],deviceID:device,credential:key)
            guard epoch == membershipEpoch, !isJoined, let nonce=proof.nonce, let challenge=proof.challengeID else { throw QuickHouseholdTransport.Failure.invalid }
            let signed=try await apple.verify(nonce:nonce)
            guard epoch == membershipEpoch, !isJoined, !Task.isCancelled, let bytes=signed.identityToken,
                  let jwt=String(data:bytes,encoding:.utf8) else { throw QuickHouseholdTransport.Failure.verification }
            let reply=try await QuickHouseholdTransport.send(["kind":"join","platform":"mac","inviteCode":entry,
                "challengeID":challenge.uuidString.lowercased(),"identityToken":jwt,"displayName":String(name.prefix(64))],deviceID:device,credential:key)
            guard let id=reply.householdID, (6...16).contains(id.count), MacHouseholdInvite.parse(id).code == id,
                  !Task.isCancelled, epoch == membershipEpoch, !isJoined,
                  let res=await post("/household/pull",["code":id,"since":0]),
                  epoch == membershipEpoch, !isJoined, !Task.isCancelled,
                  let snapshot=res["household"] as? [String:Any],snapshot["code"] as? String == id,
                  let rows=snapshot["members"] as? [[String:Any]],
                  rows.contains(where:{$0["memberId"] as? String == device && $0["role"] as? String == "member"})
            else { throw QuickHouseholdTransport.Failure.invalid }
            code=id
            memberName=name.isEmpty ? memberName : name
            store.writerID=device
            lastPulledAt=0
            persistIdentity()
            await apply(snapshot,into:store)
            guard epoch == membershipEpoch, !Task.isCancelled else { return false }
            status = .synced(Date())
            startAutoSync(store:store)
            return true
        } catch {
            if epoch == membershipEpoch { status = .failed(error.localizedDescription) }
            return false
        }
    }

    @ObservationIgnored private var householdMigrationActive = false

    /// Connect to the destination while keeping membership and history in the old kitchen.
    /// Only missing records are copied; old deletion markers never leave the source.
    func migrateHousehold(entry: String, apple: QuickHouseholdAppleFlow, store: MacKitchenStore, onSignIn: (Bool) -> Void = { _ in }) async throws -> Int {
        guard isJoined, !status.isBusy, !householdMigrationActive, entry.count == 4 else {
            throw MacServiceError.invalidRequest("Wait for current sync to finish, then enter your iPhone’s four-character code.")
        }
        let original = code, epoch = membershipEpoch, device = memberID
        householdMigrationActive = true
        status = .syncing
        defer {
            householdMigrationActive = false
            if case .syncing = status { status = .idle }
        }
        func sameSource() -> Bool { !Task.isCancelled && epoch == membershipEpoch && code == original }
        func snapshot(_ id: String) async throws -> [String:Any] {
            guard let result = await post("/household/pull",["code":id,"since":0,"sinceRevision":0]),
                  let document = result["household"] as? [String:Any],
                  document["code"] as? String == id, sameSource() else {
                throw MacServiceError.malformedResponse("Couldn’t verify a full household snapshot. No local membership was changed.")
            }
            return document
        }
        let source = try await snapshot(original)
        guard let key = await Task.detached(priority:.userInitiated, operation:{
            MacHouseholdCredential.load(mode:.noninteractiveExisting)
        }).value, sameSource() else { throw QuickHouseholdTransport.Failure.verification }
        let recovery = try MacHouseholdMigrationPlan.recoveryFolder()
        try MacHouseholdMigrationPlan.save(source,in:recovery,name:"source-household.json")
        try MacHouseholdMigrationPlan.save(store.exportData(),in:recovery,name:"iMac-local-stocked.json")
        let challenge = try await QuickHouseholdTransport.send(["kind":"challenge","platform":"mac"],deviceID:device,credential:key)
        guard let nonce=challenge.nonce, let ticket=challenge.challengeID, sameSource() else { throw QuickHouseholdTransport.Failure.invalid }
        let signed: ASAuthorizationAppleIDCredential
        do {
            onSignIn(true)
            defer { onSignIn(false) }
            signed = try await apple.verify(nonce:nonce)
        }
        guard sameSource(), let data=signed.identityToken, let jwt=String(data:data,encoding:.utf8) else {
            throw QuickHouseholdTransport.Failure.verification
        }
        let reply = try await QuickHouseholdTransport.send(["kind":"join","platform":"mac","inviteCode":entry,
            "challengeID":ticket.uuidString.lowercased(),"identityToken":jwt,"displayName":String(memberName.prefix(64))],
            deviceID:device,credential:key)
        guard let destination=reply.householdID, destination != original,
              (6...16).contains(destination.count), MacHouseholdInvite.parse(destination).code == destination, sameSource() else {
            throw MacServiceError.invalidRequest("That code did not lead to a different verified household.")
        }
        let target = try await snapshot(destination)
        guard let roster = target["members"] as? [[String:Any]],
              roster.contains(where: { $0["memberId"] as? String == device }) else {
            throw QuickHouseholdTransport.Failure.verification
        }
        try MacHouseholdMigrationPlan.save(target,in:recovery,name:"destination-before-merge.json")
        let local: [String:[[String:Any]]] = [
            "inventory":store.inventory.filter{!pendingInventoryDeletes.contains($0.id.uuidString)}.map(inventoryDict),
            "grocery":store.grocery.filter{!pendingGroceryDeletes.contains($0.id.uuidString)}.map(groceryDict),
            "userRecipes":store.recipes.filter{!pendingRecipeDeletes.contains($0.id.uuidString)}.compactMap(Self.userRecipeDict),
            "plannedMeals":store.plannedMeals.filter{!pendingMealDeletes.contains($0.id.uuidString)}.compactMap(plannedMealDict)
        ]
        let plan = try MacHouseholdMigrationPlan.build(source:source,destination:target,local:local)
        try MacHouseholdMigrationPlan.save(["copy":plan.rows,"preservedVersions":plan.differences],in:recovery,name:"merge-plan.json")
        for batch in plan.batches {
            guard sameSource(), let ack = await post("/household/push",[
                "code":destination,"actorId":device,"responseMode":"ack",batch.key:batch.rows
            ]), ack["ok"] as? Bool == true else {
                throw MacServiceError.malformedResponse("The merge stopped. Backups and old membership are intact; retrying won’t duplicate records.")
            }
        }
        let merged=try await snapshot(destination)
        guard plan.verify(merged, keeping:target) else {
            throw MacServiceError.malformedResponse("Some records weren’t verified. Your original household and both backups are intact. The iMac has not switched.")
        }
        try MacHouseholdMigrationPlan.save(merged,in:recovery,name:"destination-after-merge.json")
        // Old tombstones are scoped to the old kitchen. Keep their backup, never send them to the new one.
        try MacHouseholdMigrationPlan.save(["inventory":Array(pendingInventoryDeletes),"grocery":Array(pendingGroceryDeletes),
             "recipes":Array(pendingRecipeDeletes),"meals":Array(pendingMealDeletes)],in:recovery,name:"source-local-deletions.json")
        guard sameSource() else { throw QuickHouseholdTransport.Failure.invalid }
        beginMembershipChange()
        pendingInventoryDeletes.removeAll()
        pendingGroceryDeletes.removeAll()
        pendingRecipeDeletes.removeAll()
        pendingMealDeletes.removeAll()
        code=destination
        householdName=""
        lastPulledAt=0
        store.writerID=device
        persistIdentity()
        // Adopt verified destination rows for active sync categories. Otherwise an older
        // source copy with a newer clock stamp could get sent on a later normal sync.
        // Original local-only versions, images and metadata are in the private recovery copy.
        if syncInventory { store.inventory=[] }
        if syncGrocery { store.grocery=[] }
        if syncRecipes { store.recipes=[] }
        if syncPlan { store.plannedMeals=[] }
        await apply(merged,into:store)
        defaults.set(localStateSignature(store),forKey:Key.localStateVersion)
        persistRecipeVersions(store.recipes)
        persistIdentity()
        status = .synced(Date())
        startAutoSync(store:store)
        return plan.rows.values.reduce(0){$0+$1.count}
    }

    /// Leave the household. Local data is left alone — leaving is about the shared copy,
    /// and silently wiping the user's kitchen because they unlinked a device would be
    /// unforgivable. Settings offers a separate explicit "remove local data".
    func leave() async {
        let transitionEpoch = beginMembershipChange()
        guard isJoined else { return }
        status = .syncing
        _ = await post("/household/leave",
                       ["code": code, "memberName": memberName, "memberId": memberID])
        guard transitionEpoch == membershipEpoch, !Task.isCancelled else { return }
        code = ""
        householdName = ""
        members = []
        lastPulledAt = 0
        pendingInventoryDeletes.removeAll()
        pendingGroceryDeletes.removeAll()
        pendingRecipeDeletes.removeAll()
        pendingMealDeletes.removeAll()
        persistIdentity()
        status = .idle
    }

    /// Rename this device's member entry.
    func setDisplayName(_ name: String) async {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isJoined, !clean.isEmpty else { return }
        memberName = clean
        _ = await post("/household/setname",
                       ["code": code, "actorId": memberID, "memberId": memberID, "name": clean])
        persistIdentity()
    }

    /// Owner/manager action: change someone's access level.
    func setRole(_ role: MacHouseholdMember.Role, for memberId: String) async {
        guard isJoined else { return }
        _ = await post("/household/setrole",
                       ["code": code, "actorId": memberID,
                        "memberId": memberId, "role": role.rawValue])
        await refreshPresence()
    }

    /// Issue a new join code, invalidating the old one.
    @discardableResult
    func regenerateCode() async -> String? {
        let transitionEpoch = beginMembershipChange()
        guard isJoined else { return nil }
        guard let response = await post("/household/regenerate", ["code": code]),
              let newCode = response["code"] as? String, !newCode.isEmpty else { return nil }
        guard transitionEpoch == membershipEpoch, !Task.isCancelled else { return nil }
        code = newCode
        persistIdentity()
        return newCode
    }

    /// Manager-created single-use invitation; never persist the invite secret.
    func createInvite() async -> String? {
        guard isJoined, let response = await post("/household/invite", ["code": code]) else { return nil }
        return response["link"] as? String
    }

    /// Who else is in the kitchen right now.
    func refreshPresence() async {
        guard isJoined else { return }
        guard let response = await post("/household/presence", ["code": code]) else { return }
        readMembers(from: response)
    }

    private func readMembers(from payload: [String: Any]?) {
        guard let payload else { return }
        if let name = payload["name"] as? String, !name.isEmpty { householdName = name }
        let raw = (payload["members"] as? [[String: Any]]) ?? []
        guard !raw.isEmpty else { return }
        members = raw.compactMap { entry in
            guard let id = entry["id"] as? String ?? entry["memberId"] as? String else { return nil }
            let role = MacHouseholdMember.Role(rawValue: (entry["role"] as? String) ?? "") ?? .member
            let custom = entry["customLabel"] as? String
            return MacHouseholdMember(id: id,
                                      name: (entry["name"] as? String) ?? "Member",
                                      role: role,
                                      customLabel: (custom?.isEmpty == false) ? custom : nil,
                                      isOnline: (entry["online"] as? Bool) ?? false,
                                      isMe: id == memberID)
        }
    }

    // MARK: - Deletion tracking
    //
    // The store calls these when the user removes something, so the next push carries the
    // tombstone. Without them a delete on the Mac is undone by the next pull.

    func noteInventoryDeleted(_ id: UUID) { pendingInventoryDeletes.insert(id.uuidString); persistIdentity() }
    func noteGroceryDeleted(_ id: UUID)   { pendingGroceryDeletes.insert(id.uuidString); persistIdentity() }
    func noteRecipeDeleted(_ id: UUID)    { pendingRecipeDeletes.insert(id.uuidString); persistIdentity() }
    func noteMealDeleted(_ id: UUID)      { pendingMealDeletes.insert(id.uuidString); persistIdentity() }

    // MARK: - Sync

    /// Push local state, then apply whatever comes back. One round trip; the Worker
    /// returns the merged household from a push, so a separate pull is only needed when
    /// there is nothing to send.
    func syncNow(store: MacKitchenStore) async {
        guard isJoined, !householdMigrationActive else { return }
        status = .syncing
        let syncEpoch = membershipEpoch
        let syncCode = code
        let sentRecipes = store.recipes

        // Most 30-second ticks have no local work. Poll the Worker with `since` in that
        // case instead of uploading and downloading the entire household again.
        let startingSignature = localStateSignature(store)
        let hasDeletes = !pendingInventoryDeletes.isEmpty || !pendingGroceryDeletes.isEmpty
            || !pendingRecipeDeletes.isEmpty || !pendingMealDeletes.isEmpty
        if !hasDeletes, defaults.string(forKey: Key.localStateVersion) == startingSignature {
            await pull(into: store)
            guard syncEpoch == membershipEpoch, !Task.isCancelled else { return }
            defaults.set(startingSignature, forKey: Key.localStateVersion)
            return
        }

        var body: [String: Any] = ["code": code, "actorId": memberID]
        if !householdName.isEmpty { body["householdName"] = householdName }

        if syncInventory {
            body["inventory"]  = store.inventory.map(inventoryDict)
            body["invDeleted"] = Array(pendingInventoryDeletes)
        }
        if syncGrocery {
            body["grocery"]    = store.grocery.map(groceryDict)
            body["groDeleted"] = Array(pendingGroceryDeletes)
        }
        let recipeBatches = syncRecipes ? recipePayloadBatches(store) : []
        if syncRecipes { body["userRecipeDeleted"] = Array(pendingRecipeDeletes) }
        if syncPlan {
            body["plannedMeals"] = store.plannedMeals.compactMap(plannedMealDict)
            body["mealDeleted"]  = Array(pendingMealDeletes)
        }

        let sentInventoryDeletes = pendingInventoryDeletes
        let sentGroceryDeletes = pendingGroceryDeletes
        let sentRecipeDeletes = pendingRecipeDeletes
        let sentMealDeletes = pendingMealDeletes
        // Attach the first recipe batch to the normal household write, then send the
        // remainder as small acknowledgement-only writes. The final write returns the
        // merged household once, avoiding N copies of a large response in memory.
        var response: [String: Any]?
        if let first = recipeBatches.first {
            body["userRecipes"] = first
        }
        let remaining = recipeBatches.dropFirst()
        body["responseMode"] = remaining.isEmpty ? "full" : "ack"
        guard let initial = await post("/household/push", body) else { return }
        guard syncEpoch == membershipEpoch, !Task.isCancelled else { return }
        response = initial

        for (offset, batch) in remaining.enumerated() {
            // Gentle backpressure prevents an initial large migration from bursting every
            // request into the Worker at once while still finishing without user action.
            try? await Task.sleep(for: .milliseconds(150))
            guard syncEpoch == membershipEpoch, !Task.isCancelled else { return }
            let isLast = offset == remaining.count - 1
            let batchBody: [String: Any] = [
                "code": syncCode,
                "actorId": memberID,
                "userRecipes": batch,
                "responseMode": isLast ? "full" : "ack",
            ]
            guard let next = await post("/household/push", batchBody) else { return }
            guard syncEpoch == membershipEpoch, !Task.isCancelled else { return }
            response = next
        }
        guard let response else { return }

        // A response acknowledges only the deletions actually sent in that request.
        if body["invDeleted"] != nil { pendingInventoryDeletes.subtract(sentInventoryDeletes) }
        if body["groDeleted"] != nil { pendingGroceryDeletes.subtract(sentGroceryDeletes) }
        if body["userRecipeDeleted"] != nil { pendingRecipeDeletes.subtract(sentRecipeDeletes) }
        if body["mealDeleted"] != nil { pendingMealDeletes.subtract(sentMealDeletes) }

        let responseEpoch = membershipEpoch
        await apply(response["household"] as? [String: Any] ?? response, into: store)
        guard responseEpoch == membershipEpoch, !Task.isCancelled else { return }
        if body["userRecipeDeleted"] != nil { persistRecipeVersions(sentRecipes) }
        defaults.set(startingSignature, forKey: Key.localStateVersion)
        lastPulledAt = Date().timeIntervalSince1970 * 1000
        persistIdentity()
        status = .synced(Date())
    }

    func pullAtLaunch(into store: MacKitchenStore) async {
        let previous = lastPulledAt
        let epoch = membershipEpoch
        if store.inventory.isEmpty && store.grocery.isEmpty && store.recipes.isEmpty {
            lastPulledAt = 0
        }
        await pull(into: store)
        if epoch == membershipEpoch, !Task.isCancelled, lastPulledAt == 0 { lastPulledAt = previous }
    }

    func resyncEverything(into store: MacKitchenStore) async {
        lastPulledAt = 0
        persistIdentity()
        await pull(into: store)
    }

    func startAutoSync(store: MacKitchenStore) {
        autoSyncTask?.cancel()
        autoSyncTask = Task { [weak self, weak store] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self?.nextAutoSyncDelay() ?? 30))
                guard let self, let store, self.isJoined else { continue }
                // A server-imposed pause is a minimum deadline, never shortened by the timer.
                guard Date() >= self.serverCooldownUntil else { continue }
                await self.syncNow(store: store)
                self.noteAutoSyncOutcome()
            }
        }
        // Returning to the app is the moment the user expects fresh phone changes.
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self, weak store] _ in
                Task { @MainActor in
                    guard let self, let store else { return }
                    await self.syncOnActivation(store: store)
                }
            }
        }
    }

    // MARK: - Adaptive cadence

    @ObservationIgnored private var serverCooldownUntil = Date.distantPast
    @ObservationIgnored private var consecutiveAutoSyncFailures = 0
    @ObservationIgnored private var lastActivationSyncAt = Date.distantPast
    @ObservationIgnored private var activationObserver: NSObjectProtocol?

    /// 30 s while the app is frontmost, 90 s in the background, and exponential (30 s → 5 min)
    /// after consecutive failures, so a broken connection or quota pause stops being hammered.
    private func nextAutoSyncDelay() -> Double {
        var delay: Double = NSApplication.shared.isActive ? 30 : 90
        if consecutiveAutoSyncFailures > 0 {
            let backoff = min(30 * pow(2, Double(min(consecutiveAutoSyncFailures - 1, 4))), 300)
            delay = max(delay, backoff)
        }
        let remaining = serverCooldownUntil.timeIntervalSinceNow
        if remaining > delay { delay = min(remaining, 600) }
        return delay
    }

    private func noteAutoSyncOutcome() {
        if case .failed = status { consecutiveAutoSyncFailures = min(consecutiveAutoSyncFailures + 1, 8) }
        else { consecutiveAutoSyncFailures = 0 }
    }

    private func syncOnActivation(store: MacKitchenStore) async {
        guard isJoined, !status.isBusy, Date() >= serverCooldownUntil,
              Date().timeIntervalSince(lastActivationSyncAt) > 15 else { return }
        lastActivationSyncAt = Date()
        await syncNow(store: store)
        noteAutoSyncOutcome()
    }

    /// Read-only refresh — used on launch and by the menu bar's Refresh command.
    func pull(into store: MacKitchenStore) async {
        guard isJoined else { return }
        status = .syncing
        guard let response = await post("/household/pull",
                                        ["code": code, "since": lastPulledAt]) else { return }
        let responseEpoch = membershipEpoch
        await apply(response["household"] as? [String: Any] ?? response, into: store)
        guard responseEpoch == membershipEpoch, !Task.isCancelled else { return }
        lastPulledAt = Date().timeIntervalSince1970 * 1000
        persistIdentity()
        status = .synced(Date())
    }

    // MARK: - Wire encoders
    //
    // Field-for-field identical to HouseholdSync.swift on iOS. Do not "tidy" these.

    private func inventoryDict(_ item: LocalInventoryItem) -> [String: Any] {
        ["id": item.id.uuidString,
         "name": item.name,
         "quantity": item.quantity,
         "zone": item.zone,
         "level": item.effectiveLevel,
         "brand": item.brand ?? "",
         "updatedAt": item.updatedAt,
         "lastWriterID": item.lastWriterID]
    }

    private func groceryDict(_ item: LocalGroceryItem) -> [String: Any] {
        ["id": item.id.uuidString,
         "name": item.name,
         "quantity": item.quantity,
         "isChecked": item.isChecked,
         "recipeSource": item.recipeSource,
         "addedByName": item.addedByName,
         "updatedAt": item.updatedAt,
         "lastWriterID": item.lastWriterID,
         "assignedTo": item.assignedTo,
         "sizeText": item.sizeText]
    }

    /// Recipes and planned meals ride as the encoded struct with the sync fields overlaid,
    /// so a field added to the model syncs without a change here. Remote-backed images
    /// travel by URL rather than being duplicated as base64; local-only images retain a
    /// bounded copy so they can still cross devices.
    nonisolated static func userRecipeDict(_ recipe: UserRecipe) -> [String: Any]? {
        var trimmed = recipe
        if trimmed.imageURL?.nilIfBlank != nil {
            trimmed.imageData = nil
        } else if let data = trimmed.imageData, data.count > Self.maxSyncedImageBytes {
            trimmed.imageData = nil
        }
        guard let data = try? JSONEncoder().encode(trimmed),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        object["updatedAt"]    = recipe.updatedAt
        object["lastWriterID"] = recipe.lastWriterID
        return object
    }

    private func recipeVersion(_ recipe: UserRecipe) -> String {
        "\(recipe.updatedAt)|\(recipe.lastWriterID)|\(recipe.imageURL ?? "")|\(recipe.imageData?.count ?? 0)"
    }

    private func storedRecipeVersions() -> [String: String] {
        guard let data = defaults.data(forKey: Key.recipeVersions),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return decoded
    }

    private func persistRecipeVersions(_ recipes: [UserRecipe]) {
        // Restored/legacy stores can contain duplicate IDs. Match household LWW so the
        // cache records the newest revision, independently of duplicate array order.
        let winners = recipes.reduce(into: [UUID: UserRecipe]()) { result, recipe in
            if let existing = result[recipe.id] {
                if HouseholdMergePolicy.remoteWins(remoteUpdatedAt: recipe.updatedAt,
                                                    remoteWriterID: recipe.lastWriterID,
                                                    localUpdatedAt: existing.updatedAt,
                                                    localWriterID: existing.lastWriterID)
                    || (recipe.updatedAt == existing.updatedAt && recipe.lastWriterID == existing.lastWriterID
                        && recipeVersion(recipe) > recipeVersion(existing)) {
                    result[recipe.id] = recipe
                }
            } else { result[recipe.id] = recipe }
        }
        let versions = winners.reduce(into: [String: String]()) { result, entry in
            result[entry.key.uuidString] = recipeVersion(entry.value)
        }
        if let data = try? JSONEncoder().encode(versions) { defaults.set(data, forKey: Key.recipeVersions) }
    }

    /// Stable, compact fingerprint of everything this Mac can push. It is intentionally
    /// based on sync revisions rather than full encoded objects, keeping the hot auto-sync
    /// path O(records) with tiny temporary allocations instead of O(payload bytes).
    private func localStateSignature(_ store: MacKitchenStore) -> String {
        var rows: [String] = [
            "i:\(syncInventory)", "g:\(syncGrocery)",
            "r:\(syncRecipes)", "p:\(syncPlan)", "n:\(householdName)",
        ]
        if syncInventory {
            rows += store.inventory.map { "i|\($0.id)|\($0.updatedAt)|\($0.lastWriterID)" }
        }
        if syncGrocery {
            rows += store.grocery.map { "g|\($0.id)|\($0.updatedAt)|\($0.lastWriterID)" }
        }
        if syncRecipes {
            rows += store.recipes.filter(\.belongsToMyCollection).map { "r|\($0.id)|\(recipeVersion($0))" }
        }
        if syncPlan {
            rows += store.plannedMeals.map { "p|\($0.id)|\($0.updatedAt)|\($0.lastWriterID)" }
        }
        // Feed the digest a row at a time. Building one giant joined String briefly
        // duplicates the complete recipe index every 30 seconds on large libraries.
        var hasher = SHA256()
        for row in rows.sorted() {
            hasher.update(data: Data(row.utf8))
            hasher.update(data: Data([0x0a]))
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Encodes only recipes that changed since the last successful push, then packs every
    /// one into byte-bounded batches. No tail trimming: an initial 900-recipe sync reaches
    /// the Worker completely, while the 30-second auto-sync normally sends zero recipes.
    private func recipePayloadBatches(_ store: MacKitchenStore) -> [[[String: Any]]] {
        let prior = storedRecipeVersions()
        let changed = store.recipes
            .filter(\.belongsToMyCollection)
            .filter { prior[$0.id.uuidString] != recipeVersion($0) }
            .sorted { $0.updatedAt < $1.updatedAt }
        guard !changed.isEmpty else { return [] }

        var batches: [[[String: Any]]] = []
        var current: [[String: Any]] = []
        var currentBytes = 2
        for recipe in changed {
            autoreleasepool {
                guard let dict = Self.userRecipeDict(recipe),
                      let encoded = try? JSONSerialization.data(withJSONObject: dict) else { return }
                let itemBytes = encoded.count + (current.isEmpty ? 0 : 1)
                if !current.isEmpty && currentBytes + itemBytes > Self.maxPushBodyBytes {
                    batches.append(current)
                    current = []
                    currentBytes = 2
                }
                current.append(dict)
                currentBytes += itemBytes
            }
        }
        if !current.isEmpty { batches.append(current) }
        log.info("recipe sync prepared \(changed.count) changed recipes in \(batches.count) complete batch(es)")
        return batches
    }

    private func plannedMealDict(_ meal: PlannedMeal) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(meal),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        object["updatedAt"]    = meal.updatedAt
        object["lastWriterID"] = meal.lastWriterID
        return object
    }

    // MARK: - Wire parsers

    private func parseInventory(_ d: [String: Any]) -> LocalInventoryItem? {
        guard let name = d["name"] as? String, !name.isEmpty else { return nil }
        let zone = (d["zone"] as? String) ?? "Pantry"
        var item = LocalInventoryItem(name: name,
                                      level: (d["level"] as? Double) ?? 1.0,
                                      zone: zone,
                                      quantity: (d["quantity"] as? Int) ?? 1)
        if let idStr = d["id"] as? String, let uuid = UUID(uuidString: idStr) { item.id = uuid }
        if let brand = d["brand"] as? String, !brand.isEmpty { item.brand = brand }
        item.storageCategory = StorageCategory(rawValue: zone) ?? .pantry
        item.updatedAt    = (d["updatedAt"] as? Double) ?? 0
        item.lastWriterID = (d["lastWriterID"] as? String) ?? ""
        return item
    }

    private func parseGrocery(_ d: [String: Any]) -> LocalGroceryItem? {
        guard let name = d["name"] as? String, !name.isEmpty else { return nil }
        var item = LocalGroceryItem()
        item.name      = name
        item.isChecked = (d["isChecked"] as? Bool) ?? false
        if let idStr = d["id"] as? String, let uuid = UUID(uuidString: idStr) { item.id = uuid }
        item.quantity     = (d["quantity"] as? Int) ?? 1
        item.recipeSource = (d["recipeSource"] as? String) ?? ""
        item.addedByName  = (d["addedByName"] as? String) ?? ""
        item.assignedTo   = (d["assignedTo"] as? String) ?? ""
        item.sizeText     = (d["sizeText"] as? String) ?? ""
        item.updatedAt    = (d["updatedAt"] as? Double) ?? 0
        item.lastWriterID = (d["lastWriterID"] as? String) ?? ""
        return item
    }

    private func decode<T: Decodable>(_ type: T.Type, from d: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Merge

    /// Fold a household payload into the local store. Merge by id, last-write-wins with the
    /// shared tie-break, tombstones applied last so a remote delete beats a stale remote add.
    private func apply(_ payload: [String: Any]?, into store: MacKitchenStore) async {
        let applyEpoch = membershipEpoch
        guard let payload, !Task.isCancelled else { return }

        if let name = payload["name"] as? String, !name.isEmpty { householdName = name }
        readMembers(from: payload)

        if syncInventory, let rows = payload["inventory"] as? [[String: Any]] {
            let remote = rows.compactMap(parseInventory)
            let deleted = Set((payload["invDeleted"] as? [String]) ?? [])
                .union(pendingInventoryDeletes)
            var merged = store.inventory
            var positions = Dictionary(merged.indices.map { (merged[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            for item in remote {
                if let index = positions[item.id] {
                    let local = merged[index]
                    if HouseholdMergePolicy.remoteWins(remoteUpdatedAt: item.updatedAt,
                                                       remoteWriterID: item.lastWriterID,
                                                       localUpdatedAt: local.updatedAt,
                                                       localWriterID: local.lastWriterID) {
                        // Keep local-only detail the wire format doesn't carry (expiry,
                        // nutrition, photo) rather than blanking it on every merge.
                        var updated = local
                        updated.name            = item.name
                        updated.quantity        = item.quantity
                        updated.level           = item.level
                        updated.storageCategory = item.storageCategory
                        updated.brand           = item.brand ?? local.brand
                        updated.updatedAt       = item.updatedAt
                        updated.lastWriterID    = item.lastWriterID
                        merged[index] = updated
                    }
                } else {
                    positions[item.id] = merged.count
                    merged.append(item)
                }
            }
            store.inventory = merged.filter { !deleted.contains($0.id.uuidString) }
        }

        if syncGrocery, let rows = payload["grocery"] as? [[String: Any]] {
            let remote = rows.compactMap(parseGrocery)
            let deleted = Set((payload["groDeleted"] as? [String]) ?? [])
                .union(pendingGroceryDeletes)
            var merged = store.grocery
            var positions = Dictionary(merged.indices.map { (merged[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            for item in remote {
                if let index = positions[item.id] {
                    let local = merged[index]
                    if HouseholdMergePolicy.remoteWins(remoteUpdatedAt: item.updatedAt,
                                                       remoteWriterID: item.lastWriterID,
                                                       localUpdatedAt: local.updatedAt,
                                                       localWriterID: local.lastWriterID) {
                        merged[index] = item
                    }
                } else {
                    positions[item.id] = merged.count
                    merged.append(item)
                }
            }
            store.grocery = merged.filter { !deleted.contains($0.id.uuidString) }
        }

        if syncRecipes, let rows = payload["userRecipes"] as? [[String: Any]] {
            let decoded = rows.compactMap { decode(UserRecipe.self, from: $0) }
            let remote = await MacRecipeImagePolicy.hydrate(decoded).map { incoming in
                var cleaned = incoming
                cleaned.title = RecipeTitlePolicy.cleaned(cleaned.title)
                return cleaned
            }
            guard applyEpoch == membershipEpoch, !Task.isCancelled else { return }
            let deleted = Set((payload["userRecipeDeleted"] as? [String]) ?? [])
                .union(pendingRecipeDeletes)
            var merged = store.recipes
            var positions = Dictionary(merged.indices.map { (merged[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            for recipe in remote {
                if let index = positions[recipe.id] {
                    let local = merged[index]
                    if HouseholdMergePolicy.remoteWins(remoteUpdatedAt: recipe.updatedAt,
                                                       remoteWriterID: recipe.lastWriterID,
                                                       localUpdatedAt: local.updatedAt,
                                                       localWriterID: local.lastWriterID) {
                        merged[index] = MacPortableRecipePolicy.repaired(recipe, preserving: local)
                    }
                } else {
                    positions[recipe.id] = merged.count
                    merged.append(MacPortableRecipePolicy.repaired(recipe))
                }
            }
            store.recipes = merged.filter { !deleted.contains($0.id.uuidString) }
        }

        if syncPlan, let rows = payload["plannedMeals"] as? [[String: Any]] {
            let remote = rows.compactMap { decode(PlannedMeal.self, from: $0) }
            let deleted = Set((payload["mealDeleted"] as? [String]) ?? [])
                .union(pendingMealDeletes)
            var merged = store.plannedMeals
            var positions = Dictionary(merged.indices.map { (merged[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            for meal in remote {
                if let index = positions[meal.id] {
                    let local = merged[index]
                    if HouseholdMergePolicy.remoteWins(remoteUpdatedAt: meal.updatedAt,
                                                       remoteWriterID: meal.lastWriterID,
                                                       localUpdatedAt: local.updatedAt,
                                                       localWriterID: local.lastWriterID) {
                        merged[index] = meal
                    }
                } else {
                    positions[meal.id] = merged.count
                    merged.append(meal)
                }
            }
            store.plannedMeals = merged.filter { !deleted.contains($0.id.uuidString) }
        }

        store.save()
    }
}


/// A membership ID is public metadata; only this Keychain credential proves ownership.
nonisolated enum MacHouseholdCredential {
    enum Mode: Sendable, Equatable {
        case noninteractiveExisting, explicitEnrollment

        init(forPOSTPath path: String) {
            self = ["/household/create", "/household/join"].contains(path)
                ? .explicitEnrollment : .noninteractiveExisting
        }

        var allowsInteraction: Bool { self == .explicitEnrollment }
        func mayCreate(after status: OSStatus) -> Bool {
            self == .explicitEnrollment && status == errSecItemNotFound
        }
    }

    static func authenticationContext(for mode: Mode) -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = !mode.allowsInteraction
        return context
    }

    static func load(mode: Mode) -> String? {
        guard !Task.isCancelled else { return nil }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.sowens.StockedMac.household",
            kSecAttrAccount as String: "membership", kSecAttrSynchronizable as String: false]
        let context = authenticationContext(for: mode)
        var read = query
        read[kSecUseAuthenticationContext as String] = context
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8), value.count == 43,
                  value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
            return value
        }
        guard mode.mayCreate(after: status), !Task.isCancelled else { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let value = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        guard !Task.isCancelled else { return nil }
        var insert = query
        insert[kSecUseAuthenticationContext as String] = context
        insert[kSecValueData as String] = Data(value.utf8)
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let inserted = SecItemAdd(insert as CFDictionary, nil)
        if inserted == errSecDuplicateItem {
            var existing: CFTypeRef?
            guard SecItemCopyMatching(read as CFDictionary, &existing) == errSecSuccess,
                  let data = existing as? Data, let saved = String(data: data, encoding: .utf8),
                  saved.count == 43,
                  saved.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
            return saved
        }
        guard inserted == errSecSuccess else { return nil }
        return value
    }
}

nonisolated enum MacHouseholdInvite {
    static func parse(_ text: String) -> (code: String, invite: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var invite: String?
        if let range = trimmed.range(of: "invite=") {
            let candidate = trimmed[range.upperBound...].prefix { !$0.isWhitespace && $0 != "&" }
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
            if (43...128).contains(candidate.count), candidate.unicodeScalars.allSatisfy({ allowed.contains($0) }) { invite = String(candidate) }
        }
        var source = trimmed
        if let join = trimmed.range(of: "/join/") {
            source = String(trimmed[join.upperBound...].prefix { $0 != "#" && $0 != "?" && $0 != "/" })
        } else if let hash = trimmed.firstIndex(of: "#") { source = String(trimmed[..<hash]) }
        let code = source.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return ((6...16).contains(code.count) ? code : "", invite)
    }
}


/// Uses the same device-authenticated path as iOS. The app never sends an
/// embedded Worker key or follows a redirect carrying household credentials.
nonisolated enum MacHouseholdTransport {
    private static let actions: Set<String> = [
        "create", "join", "leave", "setname", "setrole", "regenerate",
        "invite", "presence", "push", "pull"
    ]
    static func url(for path: String) -> URL? {
        let prefix = "/household/"
        guard path.hasPrefix(prefix) else { return nil }
        let action = String(path.dropFirst(prefix.count))
        guard actions.contains(action) else { return nil }
        // Keep existing Mac setup semantics. The stricter iOS creation flow needs
        // a separate durable enrollment intent; this patch does not change enrollment.
        let apiPrefix = action == "create"
            ? "/_unified/mobile/stocked/household/" : "/_unified/mobile/stocked/household/v2/"
        return URL(string: MacBuildConfig.receiptWorkerURL + apiPrefix + action)
    }
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: MacHouseholdNoRedirect(), delegateQueue: nil)
    }()
}

private final class MacHouseholdNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
import AuthenticationServices
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated enum QuickHouseholdTransport {
    struct Reply: Decodable, Sendable {
        var inviteCode: String?
        var householdID: String?
        var nonce: String?
        var challengeID: UUID?
    }
    enum Failure: LocalizedError {
        case response(Int), invalid, verification
        var errorDescription: String? {
            switch self {
            case .response(401), .verification: "Apple couldn’t verify your sign-in. Try again."
            case .response(403): "Only the household owner can manage the code."
            case .response(404): "That code isn’t active. Ask the owner for the current code."
            case .response(409): "This device couldn’t safely reconnect to the household."
            case .response(429): "Too many tries. Wait before trying again."
            default: "Couldn’t reach household sharing. Try again."
            }
        }
    }
    static func code(_ input: String) -> String {
        String(input.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(4))
    }
    static func send(_ fields: [String:String], deviceID: String, credential: String) async throws -> Reply {
        let url = URL(string: "https://api.sowensstudios.com/_unified/mobile/stocked/quick-invite/v1")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(deviceID, forHTTPHeaderField: "X-Household-Member")
        request.setValue(credential, forHTTPHeaderField: "X-Household-Credential")
        request.httpBody = try JSONEncoder().encode(fields)
        let (data,response) = try await session.data(for: request)
        guard let result = response as? HTTPURLResponse else { throw Failure.invalid }
        guard result.statusCode == 200 else { throw Failure.response(result.statusCode) }
        return try JSONDecoder().decode(Reply.self, from: data)
    }
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: QuickHouseholdNoRedirect(), delegateQueue: nil)
    }()
}

private final class QuickHouseholdNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor final class QuickHouseholdAppleFlow: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private enum FlowError: LocalizedError {
        case noWindow, timedOut

        var errorDescription: String? {
            switch self {
            case .noWindow: return "Bring Stocked to the front, then try again."
            case .timedOut: return "Sign in with Apple didn’t finish. Try again with the same code."
            }
        }
    }

    private var controller: ASAuthorizationController?
    private var anchor: ASPresentationAnchor?
    private var continuation: CheckedContinuation<ASAuthorizationAppleIDCredential, any Error>?
    private var timeout: Task<Void, Never>?

    func verify(nonce: String) async throws -> ASAuthorizationAppleIDCredential {
        guard controller == nil else { throw QuickHouseholdTransport.Failure.verification }
        #if os(macOS)
        let window = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }.first { $0.isVisible }
        #else
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.first(where: { $0.isKeyWindow })
        #endif
        guard let window else { throw FlowError.noWindow }
        let req = ASAuthorizationAppleIDProvider().createRequest()
        req.nonce = nonce
        let next = ASAuthorizationController(authorizationRequests: [req])
        next.delegate = self
        next.presentationContextProvider = self
        anchor = window
        controller = next
        return try await withCheckedThrowingContinuation { c in
            continuation = c
            timeout = Task { @MainActor [weak self, weak next] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self, let next, self.controller === next else { return }
                self.finish(next, result: .failure(FlowError.timedOut))
                next.cancel()
            }
            next.performRequests()
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        // No requests are started without a visible window. Only a retired
        // controller can reach the fallback after its request has settled.
        anchor ?? ASPresentationAnchor()
    }

    private func finish(_ controller: ASAuthorizationController, result: Result<ASAuthorizationAppleIDCredential, any Error>) {
        guard self.controller === controller, let next = continuation else { return }
        continuation = nil
        timeout?.cancel()
        timeout = nil
        self.controller = nil
        anchor = nil
        next.resume(with: result)
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        if let credential = authorization.credential as? ASAuthorizationAppleIDCredential {
            finish(controller, result: .success(credential))
        } else {
            finish(controller, result: .failure(QuickHouseholdTransport.Failure.verification))
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        finish(controller, result: .failure(error))
    }
}

/// Insert-only household copy. Conflicting versions stay intact in both recovery snapshots.
nonisolated struct MacHouseholdMigrationPlan {
    let rows: [String:[[String:Any]]]
    let differences: Int
    let batches: [(key:String,rows:[[String:Any]])]
    static let fields: [String:String] = [
        "inventory":"invDeleted","grocery":"groDeleted","userRecipes":"userRecipeDeleted",
        "genRecipes":"genRecipeDeleted","plannedMeals":"mealDeleted","leftovers":"leftoversDeleted",
        "familyProfiles":"familyProfilesDeleted","events":"eventsDeleted","sharedExpenses":"sharedExpensesDeleted",
        "storeLayouts":"storeLayoutsDeleted","gardenHarvests":"gardenHarvestsDeleted","containerLabels":"containerLabelsDeleted",
        "takeoutLog":"takeoutLogDeleted","activeCookSessions":"activeCookSessionsDeleted",
        "scheduledMeals":"scheduledMealsDeleted","mealPlanRules":"mealPlanRulesDeleted",
        "mealPlanTemplates":"mealPlanTemplatesDeleted","smartCookbooks":"smartCookbooksDeleted"
    ]
    static func identity(_ row:[String:Any],_ key:String) -> String? {
        guard let id=row[key == "storeLayouts" ? "store" : "id"] as? String, !id.isEmpty else { return nil }
        return id.lowercased()
    }
    static func index(_ rows:[[String:Any]],key:String) -> [String:[String:Any]] {
        Dictionary(rows.compactMap{ row in identity(row,key).map{($0,row)} },uniquingKeysWith:{a,b in
            (a["updatedAt"] as? Double ?? 0) >= (b["updatedAt"] as? Double ?? 0) ? a : b
        })
    }
    static func build(source:[String:Any], destination:[String:Any], local:[String:[[String:Any]]]) throws -> Self {
        var all:[String:[[String:Any]]] = [:], differences=0
        var batches:[(key:String,rows:[[String:Any]])] = []
        for key in fields.keys.sorted() {
            guard let deletion=fields[key] else { continue }
            let incoming=(source[key] as? [[String:Any]] ?? [])+(local[key] ?? [])
            let original=index(destination[key] as? [[String:Any]] ?? [],key:key)
            let deleted=Set((destination[deletion] as? [String] ?? []).map{$0.lowercased()})
            let sourceDeleted=Set((source[deletion] as? [String] ?? []).map{$0.lowercased()})
            guard incoming.allSatisfy({identity($0,key) != nil}) else { throw MacServiceError.malformedResponse("Some records cannot be safely identified; review the recovery snapshot.") }
            let prepared=index(incoming,key:key)
            var fresh:[[String:Any]]=[]
            for id in prepared.keys.sorted() {
                guard let value=prepared[id], !sourceDeleted.contains(id) else { continue }
                if deleted.contains(id) { differences += 1; continue }
                if let existing=original[id] {
                    if !NSDictionary(dictionary:existing).isEqual(to:value) { differences += 1 }
                    continue
                }
                // Import cannot outrank any newer concurrent edit with the same identity.
                var copy=value
                copy["updatedAt"]=Int(min(max(value["updatedAt"] as? Double ?? 0,0),Date().timeIntervalSince1970*1000))
                fresh.append(copy)
            }
            guard original.count+fresh.count<=2000 else { throw MacServiceError.invalidRequest("The destination would exceed the safe limit for a collection. No merge was started.") }
            if !fresh.isEmpty { all[key]=fresh }
            var part:[[String:Any]]=[]
            var bytes=0
            for row in fresh {
                let size=try JSONSerialization.data(withJSONObject:row).count+4
                guard size<1_800_000 else { throw MacServiceError.invalidRequest("One record is too large to share. Its original is preserved in the recovery copy.") }
                if !part.isEmpty, bytes+size>650_000 {
                    batches.append((key,part)); part=[]; bytes=0
                }
                part.append(row); bytes += size
            }
            if !part.isEmpty { batches.append((key,part)) }
        }
        return Self(rows:all,differences:differences,batches:batches)
    }
    func verify(_ current:[String:Any],keeping destination:[String:Any]) -> Bool {
        for key in Self.fields.keys {
            let got=Set(Self.index(current[key] as? [[String:Any]] ?? [],key:key).keys)
            let before=Set(Self.index(destination[key] as? [[String:Any]] ?? [],key:key).keys)
            let added=Set(Self.index(rows[key] ?? [],key:key).keys)
            guard before.union(added).isSubset(of:got) else { return false }
        }
        return true
    }
    static func recoveryFolder() throws -> URL {
        guard let base=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first else { throw CocoaError(.fileNoSuchFile) }
        let folder=base.appendingPathComponent("com.sowens.StockedMac/Household Recovery/"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        return folder
    }
    static func save(_ object:Any,in folder:URL,name:String) throws {
        let bytes:Data
        if let existing=object as? Data { bytes=existing }
        else { bytes=try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]) }
        let target=folder.appendingPathComponent(name)
        try bytes.write(to:target,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:target.path)
        guard try Data(contentsOf:target)==bytes else { throw CocoaError(.fileReadCorruptFile) }
    }
}
